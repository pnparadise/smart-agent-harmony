import { common } from '@kit.AbilityKit';
import { WEB_SHORTCUT_TARGET_KEY, WebShortcutTarget } from '../entryability/WebShortcutState';
import { PAGE_BACKGROUND } from './PageStyle';
import { WebBrowserHost } from './WebBrowserHost';
import { WebShortcutIconService } from './WebShortcutIconService';

@Entry({ useSharedStorage: true })
@Component
struct WebShortcut {
  @LocalStorageProp(WEB_SHORTCUT_TARGET_KEY) @Watch('onShortcutTargetChanged')
  private target: WebShortcutTarget = new WebShortcutTarget();
  @State private launchCoverVisible: boolean = true;
  @State private launchIconFileSource: string = '';
  @State private shortcutVisible: boolean = true;
  private backHandler?: () => boolean;

  aboutToAppear(): void {
    this.updateLaunchIcon(this.target.url);
  }

  onPageHide(): void {
    this.shortcutVisible = false;
  }

  onPageShow(): void {
    this.shortcutVisible = true;
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.target.url.length > 0) {
        WebBrowserHost({
          shortcutVisible: this.shortcutVisible,
          target: this.target,
          onFirstContentVisible: () => {
            this.launchCoverVisible = false;
          },
          onNavigationFailed: () => {
            this.launchCoverVisible = false;
          },
          onClose: () => {
            this.closeShortcut();
          },
          onBackHandlerReady: (handler: () => boolean) => {
            this.backHandler = handler;
          },
          onBackHandlerRelease: () => {
            this.backHandler = undefined;
          }
        });
      }

      if (this.launchCoverVisible || this.target.url.length === 0) {
        WebShortcutLaunchCover({ iconFileSource: this.launchIconFileSource })
          .zIndex(20)
      }
    }
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
  }

  onBackPress(): boolean {
    if (this.backHandler !== undefined) {
      return this.backHandler();
    }
    this.closeShortcut();
    return true;
  }

  private onShortcutTargetChanged(): void {
    this.updateLaunchIcon(this.target.url);
  }

  private closeShortcut(): void {
    const context = getContext(this) as common.UIAbilityContext;
    context.terminateSelf().catch(() => {
    });
  }

  private updateLaunchIcon(url: string): void {
    if (url.length === 0) {
      this.launchIconFileSource = '';
      return;
    }
    const context = getContext(this) as common.UIAbilityContext;
    this.launchIconFileSource = new WebShortcutIconService(context).foregroundIconFileSource(this.normalizeIconUrl(url));
  }

  private normalizeIconUrl(value: string): string {
    const input = value.trim();
    if (input.startsWith('http://') || input.startsWith('https://') ||
      input.startsWith('file://') || input.startsWith('resource://') || input.startsWith('about:')) {
      return input;
    }
    const schemeIndex = input.indexOf(':');
    if (schemeIndex > 0 && input.indexOf('/') >= schemeIndex) {
      return input;
    }
    if (input.indexOf('.') >= 0 && input.indexOf(' ') < 0) {
      return 'https://' + input;
    }
    return input;
  }
}

@Component
struct WebShortcutLaunchCover {
  @Prop iconFileSource: string = '';

  build() {
    Column() {
      Image(this.iconSource())
        .width(72)
        .height(72)
        .objectFit(ImageFit.Contain)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(PAGE_BACKGROUND)
  }

  private iconSource(): ResourceStr {
    return this.iconFileSource.length > 0 ? this.iconFileSource : $r('app.media.ic_browser_shortcut');
  }
}
