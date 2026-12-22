import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { wifiManager } from '@kit.ConnectivityKit';
import { connection } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  ActiveTunnelInfo,
  AgentRule,
  AgentRuleType,
  hasActiveTunnelSelection,
  loadActiveTunnelInfo,
  loadAgentRules,
  loadSmartAgentEnabled,
  loadTunnels,
  TunnelConfig
} from './ConfigStore';

const DOMAIN = 0x0001;
const TAG = 'SmartAgentStrategy';
const NETWORK_FAMILY_IPV4 = 1;
const NETWORK_FAMILY_IPV6 = 2;

type StrategyContext = common.UIAbilityContext | common.VpnExtensionContext;

export interface SmartAgentNetworkSnapshot {
  netId: number;
  isDefaultNetworkAvailable: boolean;
  isValidated: boolean;
  isWifi: boolean;
  wifiSsid: string;
  wifiGateway: string;
  ipv4Available: boolean;
  ipv6Available: boolean;
}

export interface SmartAgentDecision {
  enabled: boolean;
  shouldConnectVpn: boolean;
  baseActiveInfo: ActiveTunnelInfo;
  selectedActiveInfo: ActiveTunnelInfo;
  matchedRuleId: string;
  matchedRuleType: AgentRuleType | '';
  matchedRuleValue: string;
  matchSource: 'manual' | 'rule' | 'direct';
  summary: string;
  network: SmartAgentNetworkSnapshot;
}

interface MatchedRuleResult {
  rule: AgentRule;
  summary: string;
}

interface ConnectionRouteLike {
  gateway?: connection.NetAddress;
  hasGateway?: boolean;
  isDefaultRoute: boolean;
}

interface ConnectionLinkAddressLike {
  address?: connection.NetAddress;
}

interface PhysicalNetworkCandidate {
  netHandle: connection.NetHandle;
  capabilities: connection.NetCapabilities;
  properties: connection.ConnectionProperties;
  score: number;
  source: string;
}

export class SmartAgentStrategy {
  private readonly context: StrategyContext;

  constructor(context: StrategyContext) {
    this.context = context;
  }

  async resolveDecision(): Promise<SmartAgentDecision> {
    const baseActiveInfo = await this.resolveBaseActiveInfo();
    const network = this.collectNetworkSnapshot();
    const enabled = await loadSmartAgentEnabled(this.context, true);
    if (!enabled) {
      return this.fallbackDecision(false, baseActiveInfo, network, 'smart agent disabled');
    }

    const rules = await loadAgentRules(this.context, true);
    const matched = this.matchRule(rules, network);
    if (matched === undefined) {
      return this.fallbackDecision(true, baseActiveInfo, network, 'no rule matched');
    }

    if (matched.rule.targetTunnelId.length === 0) {
      return {
        enabled: true,
        shouldConnectVpn: false,
        baseActiveInfo: baseActiveInfo,
        selectedActiveInfo: this.emptyActiveInfo(),
        matchedRuleId: matched.rule.id,
        matchedRuleType: matched.rule.type,
        matchedRuleValue: matched.rule.matchValue,
        matchSource: 'direct',
        summary: matched.summary + ' -> direct',
        network: network
      };
    }

    const tunnels = await loadTunnels(this.context, true);
    const targetTunnel = this.findTunnelById(tunnels, matched.rule.targetTunnelId);
    if (targetTunnel === undefined) {
      hilog.warn(
        DOMAIN,
        TAG,
        'matched rule target tunnel missing ruleId=%{public}s targetTunnelId=%{public}s',
        matched.rule.id,
        matched.rule.targetTunnelId
      );
      return this.fallbackDecision(true, baseActiveInfo, network, matched.summary + ' -> target missing');
    }

    return {
      enabled: true,
      shouldConnectVpn: targetTunnel.configText.length > 0,
      baseActiveInfo: baseActiveInfo,
      selectedActiveInfo: {
        id: targetTunnel.id,
        name: targetTunnel.name,
        configText: targetTunnel.configText
      },
      matchedRuleId: matched.rule.id,
      matchedRuleType: matched.rule.type,
      matchedRuleValue: matched.rule.matchValue,
      matchSource: 'rule',
      summary: matched.summary + ' -> ' + targetTunnel.name,
      network: network
    };
  }

  private fallbackDecision(
    enabled: boolean,
    baseActiveInfo: ActiveTunnelInfo,
    network: SmartAgentNetworkSnapshot,
    summary: string
  ): SmartAgentDecision {
    return {
      enabled: enabled,
      shouldConnectVpn: baseActiveInfo.configText.length > 0,
      baseActiveInfo: baseActiveInfo,
      selectedActiveInfo: baseActiveInfo,
      matchedRuleId: '',
      matchedRuleType: '',
      matchedRuleValue: '',
      matchSource: 'manual',
      summary: summary,
      network: network
    };
  }

  collectNetworkSnapshot(): SmartAgentNetworkSnapshot {
    const snapshot: SmartAgentNetworkSnapshot = {
      netId: 0,
      isDefaultNetworkAvailable: false,
      isValidated: false,
      isWifi: false,
      wifiSsid: '',
      wifiGateway: '',
      ipv4Available: false,
      ipv6Available: false
    };

    try {
      const physical = this.resolvePhysicalNetwork();
      if (physical === undefined) {
        return snapshot;
      }

      snapshot.netId = physical.netHandle.netId;
      snapshot.isDefaultNetworkAvailable = true;
      const bearerTypes: connection.NetBearType[] = physical.capabilities.bearerTypes || [];
      const networkCaps: connection.NetCap[] = physical.capabilities.networkCap || [];
      snapshot.isValidated = networkCaps.includes(connection.NetCap.NET_CAPABILITY_VALIDATED);
      snapshot.isWifi = bearerTypes.includes(connection.NetBearType.BEARER_WIFI);

      const routes = (physical.properties.routes || []) as ConnectionRouteLike[];
      const linkAddresses = (physical.properties.linkAddresses || []) as ConnectionLinkAddressLike[];
      snapshot.ipv4Available = this.hasLinkAddressFamily(linkAddresses, NETWORK_FAMILY_IPV4) ||
        this.hasGatewayFamily(routes, NETWORK_FAMILY_IPV4);
      snapshot.ipv6Available = this.hasLinkAddressFamily(linkAddresses, NETWORK_FAMILY_IPV6) ||
        this.hasGatewayFamily(routes, NETWORK_FAMILY_IPV6);

      if (snapshot.isWifi) {
        snapshot.wifiSsid = this.resolveLinkedWifiSsid();
        snapshot.wifiGateway = this.resolveWifiGateway(routes);
      }
      hilog.info(
        DOMAIN,
        TAG,
        'network snapshot source=%{public}s netId=%{public}d isWifi=%{public}s gw=%{public}s ipv4=%{public}s ipv6=%{public}s validated=%{public}s',
        physical.source,
        snapshot.netId,
        String(snapshot.isWifi),
        snapshot.wifiGateway,
        String(snapshot.ipv4Available),
        String(snapshot.ipv6Available),
        String(snapshot.isValidated)
      );
    } catch (err) {
      const error = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'collect network snapshot failed: %{public}s', this.formatError(error));
    }

    return snapshot;
  }

  resolvePhysicalNetHandle(): connection.NetHandle | undefined {
    const physical = this.resolvePhysicalNetwork();
    if (physical === undefined) {
      return undefined;
    }
    return physical.netHandle;
  }

  private resolvePhysicalNetwork(): PhysicalNetworkCandidate | undefined {
    try {
      const defaultNet = connection.getDefaultNetSync();
      if (defaultNet.netId !== 0) {
        const defaultCandidate = this.buildPhysicalNetworkCandidate(defaultNet, 'default');
        if (defaultCandidate !== undefined) {
          return defaultCandidate;
        }
      }
    } catch (err) {
      const error = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'query default network failed: %{public}s', this.formatError(error));
    }

    let netHandles: connection.NetHandle[] = [];
    try {
      netHandles = connection.getAllNetsSync();
    } catch (err) {
      const error = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'query all networks failed: %{public}s', this.formatError(error));
      return undefined;
    }

    let bestCandidate: PhysicalNetworkCandidate | undefined = undefined;
    for (let index = 0; index < netHandles.length; index++) {
      const candidate = this.buildPhysicalNetworkCandidate(netHandles[index], 'allNets');
      if (candidate === undefined) {
        continue;
      }
      if (bestCandidate === undefined ||
        candidate.score > bestCandidate.score ||
        (candidate.score === bestCandidate.score && candidate.netHandle.netId > bestCandidate.netHandle.netId)) {
        bestCandidate = candidate;
      }
    }
    return bestCandidate;
  }

  private buildPhysicalNetworkCandidate(
    netHandle: connection.NetHandle,
    source: string
  ): PhysicalNetworkCandidate | undefined {
    if (netHandle.netId === 0) {
      return undefined;
    }
    try {
      const capabilities = connection.getNetCapabilitiesSync(netHandle);
      const bearerTypes: connection.NetBearType[] = capabilities.bearerTypes || [];
      if (bearerTypes.includes(connection.NetBearType.BEARER_VPN)) {
        return undefined;
      }
      const properties = connection.getConnectionPropertiesSync(netHandle);
      const candidate: PhysicalNetworkCandidate = {
        netHandle: netHandle,
        capabilities: capabilities,
        properties: properties,
        score: this.scorePhysicalNetwork(capabilities, properties),
        source: source
      };
      return candidate;
    } catch (err) {
      const error = err as BusinessError;
      hilog.warn(
        DOMAIN,
        TAG,
        'inspect physical network failed source=%{public}s netId=%{public}d error=%{public}s',
        source,
        netHandle.netId,
        this.formatError(error)
      );
      return undefined;
    }
  }

  private scorePhysicalNetwork(
    capabilities: connection.NetCapabilities,
    properties: connection.ConnectionProperties
  ): number {
    const bearerTypes: connection.NetBearType[] = capabilities.bearerTypes || [];
    const networkCaps: connection.NetCap[] = capabilities.networkCap || [];
    const routes = (properties.routes || []) as ConnectionRouteLike[];
    const linkAddresses = (properties.linkAddresses || []) as ConnectionLinkAddressLike[];
    let score = 0;
    if (networkCaps.includes(connection.NetCap.NET_CAPABILITY_INTERNET)) {
      score += 10000;
    }
    if (networkCaps.includes(connection.NetCap.NET_CAPABILITY_VALIDATED)) {
      score += 1000;
    }
    if (bearerTypes.includes(connection.NetBearType.BEARER_ETHERNET)) {
      score += 400;
    } else if (bearerTypes.includes(connection.NetBearType.BEARER_WIFI)) {
      score += 300;
    } else if (bearerTypes.includes(connection.NetBearType.BEARER_CELLULAR)) {
      score += 200;
    } else if (bearerTypes.includes(connection.NetBearType.BEARER_BLUETOOTH)) {
      score += 100;
    } else {
      score += 50;
    }
    if (this.hasDefaultRoute(routes)) {
      score += 20;
    }
    if (linkAddresses.length > 0 || routes.length > 0) {
      score += 10;
    }
    return score;
  }

  private hasDefaultRoute(routes: ConnectionRouteLike[]): boolean {
    for (let index = 0; index < routes.length; index++) {
      if (routes[index].isDefaultRoute) {
        return true;
      }
    }
    return false;
  }

  private async resolveBaseActiveInfo(): Promise<ActiveTunnelInfo> {
    const activeInfo = await loadActiveTunnelInfo(this.context, true);
    if (hasActiveTunnelSelection(activeInfo)) {
      return activeInfo;
    }

    return {
      id: '',
      name: '',
      configText: ''
    };
  }

  private matchRule(rules: AgentRule[], network: SmartAgentNetworkSnapshot): MatchedRuleResult | undefined {
    for (let index = 0; index < rules.length; index++) {
      const rule = rules[index];
      if (!rule.enabled) {
        continue;
      }
      if (!this.ruleMatches(rule, network)) {
        continue;
      }
      return {
        rule: rule,
        summary: this.ruleSummary(rule, network)
      };
    }
    return undefined;
  }

  private ruleMatches(rule: AgentRule, network: SmartAgentNetworkSnapshot): boolean {
    if (rule.type === 'wifiGateway') {
      return network.isWifi &&
        network.wifiGateway.length > 0 &&
        this.normalizeValue(rule.matchValue) === this.normalizeValue(network.wifiGateway);
    }
    if (rule.type === 'wifiSsid') {
      return network.isWifi &&
        network.wifiSsid.length > 0 &&
        this.normalizeSsid(rule.matchValue) === this.normalizeSsid(network.wifiSsid);
    }
    if (rule.type === 'ipv6Available') {
      return network.ipv6Available;
    }
    return network.ipv4Available;
  }

  private ruleSummary(rule: AgentRule, network: SmartAgentNetworkSnapshot): string {
    if (rule.type === 'wifiGateway') {
      return 'wifi gateway=' + network.wifiGateway;
    }
    if (rule.type === 'wifiSsid') {
      return 'wifi ssid=' + network.wifiSsid;
    }
    if (rule.type === 'ipv6Available') {
      return 'ipv6 available';
    }
    return 'ipv4 available';
  }

  private resolveLinkedWifiSsid(): string {
    try {
      const linkedInfo = wifiManager.getLinkedInfoSync();
      return this.normalizeSsid(linkedInfo.ssid);
    } catch (err) {
      const error = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'resolve wifi ssid failed: %{public}s', this.formatError(error));
      return '';
    }
  }

  private resolveWifiGateway(routes: ConnectionRouteLike[]): string {
    for (let index = 0; index < routes.length; index++) {
      const route = routes[index];
      if (!route.isDefaultRoute) {
        continue;
      }
      const gateway = this.extractIpv4Gateway(route);
      if (gateway.length > 0) {
        return gateway;
      }
    }

    for (let index = 0; index < routes.length; index++) {
      const gateway = this.extractIpv4Gateway(routes[index]);
      if (gateway.length > 0) {
        return gateway;
      }
    }
    return '';
  }

  private extractIpv4Gateway(route: ConnectionRouteLike): string {
    if (route.hasGateway === false || route.gateway === undefined) {
      return '';
    }
    const address = this.normalizeValue(route.gateway.address || '');
    if (address.length === 0 || address === '0.0.0.0') {
      return '';
    }
    if (route.gateway.family === NETWORK_FAMILY_IPV6) {
      return '';
    }
    if (route.gateway.family === NETWORK_FAMILY_IPV4 || this.isIpv4Address(address)) {
      return address;
    }
    return '';
  }

  private hasLinkAddressFamily(linkAddresses: ConnectionLinkAddressLike[], family: number): boolean {
    for (let index = 0; index < linkAddresses.length; index++) {
      const linkAddress = linkAddresses[index];
      if (linkAddress.address === undefined) {
        continue;
      }
      if (this.matchesAddressFamily(linkAddress.address, family)) {
        return true;
      }
    }
    return false;
  }

  private hasGatewayFamily(routes: ConnectionRouteLike[], family: number): boolean {
    for (let index = 0; index < routes.length; index++) {
      const route = routes[index];
      if (route.hasGateway === false || route.gateway === undefined) {
        continue;
      }
      if (this.matchesAddressFamily(route.gateway, family)) {
        return true;
      }
    }
    return false;
  }

  private matchesAddressFamily(netAddress: connection.NetAddress, family: number): boolean {
    const address = this.normalizeValue(netAddress.address || '');
    if (address.length === 0 || address === '0.0.0.0' || address === '::') {
      return false;
    }
    if (family === NETWORK_FAMILY_IPV4) {
      if (netAddress.family === NETWORK_FAMILY_IPV6) {
        return false;
      }
      return netAddress.family === NETWORK_FAMILY_IPV4 || this.isIpv4Address(address);
    }
    if (netAddress.family === NETWORK_FAMILY_IPV4) {
      return false;
    }
    return netAddress.family === NETWORK_FAMILY_IPV6 || this.isIpv6Address(address);
  }

  private isIpv4Address(value: string): boolean {
    if (value.indexOf(':') >= 0) {
      return false;
    }
    const parts = value.split('.');
    if (parts.length !== 4) {
      return false;
    }
    for (let index = 0; index < parts.length; index++) {
      const part = parts[index];
      if (part.length === 0 || part.length > 3) {
        return false;
      }
      const parsed = Number(part);
      if (!Number.isInteger(parsed) || parsed < 0 || parsed > 255) {
        return false;
      }
    }
    return true;
  }

  private isIpv6Address(value: string): boolean {
    return value.indexOf(':') >= 0;
  }

  private findTunnelById(tunnels: TunnelConfig[], tunnelId: string): TunnelConfig | undefined {
    for (let index = 0; index < tunnels.length; index++) {
      const tunnel = tunnels[index];
      if (tunnel.id === tunnelId) {
        return tunnel;
      }
    }
    return undefined;
  }

  private emptyActiveInfo(): ActiveTunnelInfo {
    return {
      id: '',
      name: '',
      configText: ''
    };
  }

  private normalizeSsid(value: string): string {
    const normalized = this.normalizeValue(value);
    if (normalized.length >= 2 && normalized[0] === '"' && normalized[normalized.length - 1] === '"') {
      return normalized.substring(1, normalized.length - 1);
    }
    return normalized;
  }

  private normalizeValue(value: string): string {
    return value.trim();
  }

  private formatError(error: BusinessError): string {
    const message = error.message ?? '';
    if (message.length > 0) {
      return 'code=' + String(error.code) + ', message=' + message;
    }
    return 'code=' + String(error.code) + ', error=' + JSON.stringify(error);
  }
}
