export const WEB_SHORTCUT_TARGET_KEY = 'webShortcutTarget';

export class WebShortcutTarget {
  url: string;
  id: string;

  constructor(url: string = '', id: string = '') {
    this.url = url;
    this.id = id;
  }
}
