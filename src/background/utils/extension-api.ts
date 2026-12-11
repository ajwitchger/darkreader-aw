import {isFirefox, isEdge} from '../../utils/platform';
import {getDuration} from '../../utils/time';
import {isPDF} from '../../utils/url';

export function canInjectScript(url: string | null | undefined): boolean {
    if (url === 'about:blank') {
        return false;
    }
    if (isFirefox) {
        return Boolean(url
            && !url.startsWith('about:')
            && !url.startsWith('moz')
            && !url.startsWith('view-source:')
            && !url.startsWith('resource:')
            && !url.startsWith('chrome:')
            && !url.startsWith('jar:')
            && !url.startsWith('https://addons.mozilla.org/')
            && !isPDF(url)
        );
    }
    if (isEdge) {
        return Boolean(url
            && !url.startsWith('chrome')
            && !url.startsWith('data')
            && !url.startsWith('devtools')
            && !url.startsWith('edge')
            && !url.startsWith('https://chrome.google.com/webstore')
            && !url.startsWith('https://chromewebstore.google.com/')
            && !url.startsWith('https://microsoftedge.microsoft.com/addons')
            && !url.startsWith('view-source')
        );
    }
    return Boolean(url
        && !url.startsWith('chrome')
        && !url.startsWith('https://chrome.google.com/webstore')
        && !url.startsWith('https://chromewebstore.google.com/')
        && !url.startsWith('data')
        && !url.startsWith('devtools')
        && !url.startsWith('view-source')
    );
}

export async function readSyncStorage<T extends {[key: string]: any}>(defaults: T): Promise<T | null> {
    return readLocalStorage(defaults);
}

export async function readLocalStorage<T extends {[key: string]: any}>(defaults: T): Promise<T> {
    return new Promise<T>((resolve) => {
        chrome.storage.local.get(defaults, (local: any) => {
            if (chrome.runtime.lastError) {
                console.error(chrome.runtime.lastError.message);
                resolve(defaults);
                return;
            }

            // Recover failed records
            const splitKeys = Object.keys(defaults).filter((key) => local[key] && local[key].__meta_split_count);
            if (splitKeys.length === 0) {
                resolve(local as T);
                return;
            }

            chrome.storage.local.get(null, (all: any) => {
                if (chrome.runtime.lastError) {
                    console.error(chrome.runtime.lastError.message);
                    for (const key of splitKeys) {
                        local[key] = defaults[key];
                    }
                    resolve(local as T);
                    return;
                }

                const repaired: {[key: string]: any} = {};
                const stale: string[] = [];
                for (const key of splitKeys) {
                    const count = all[key] && all[key].__meta_split_count;
                    if (!count) {
                        local[key] = defaults[key];
                        repaired[key] = defaults[key];
                        continue;
                    }
                    let string = '';
                    for (let i = 0; i < count; i++) {
                        string += all[`${key}_${i.toString(36)}`];
                        stale.push(`${key}_${i.toString(36)}`);
                    }
                    try {
                        local[key] = JSON.parse(string);
                    } catch (error) {
                        console.error(`${key}: Could not recover split record from local storage`);
                        local[key] = defaults[key];
                    }
                    repaired[key] = local[key];
                }

                chrome.storage.local.set(repaired, () => {
                    if (chrome.runtime.lastError) {
                        console.error(chrome.runtime.lastError.message);
                    }
                    if (stale.length === 0) {
                        resolve(local as T);
                        return;
                    }
                    chrome.storage.local.remove(stale, () => {
                        if (chrome.runtime.lastError) {
                            console.error(chrome.runtime.lastError.message);
                        }
                        resolve(local as T);
                    });
                });
            });
        });
    });
}


export async function writeSyncStorage<T extends {[key: string]: any}>(values: T): Promise<void> {
    return writeLocalStorage(values);
}

export async function writeLocalStorage<T extends {[key: string]: any}>(values: T): Promise<void> {
    return new Promise<void>((resolve) => {
        chrome.storage.local.set(values, () => {
            resolve();
        });
    });
}

export async function removeLocalStorage(keys: string[]): Promise<void> {
    return new Promise<void>((resolve) => {
        chrome.storage.local.remove(keys, () => {
            resolve();
        });
    });
}

export async function getCommands(): Promise<chrome.commands.Command[]> {
    return new Promise<chrome.commands.Command[]>((resolve) => {
        if (!chrome.commands) {
            resolve([]);
            return;
        }
        chrome.commands.getAll((commands) => {
            if (commands) {
                resolve(commands);
            } else {
                resolve([]);
            }
        });
    });
}

export function keepListeningToEvents(): () => void {
    let intervalId = 0;
    const keepHopeAlive = () => {
        intervalId = setInterval(chrome.runtime.getPlatformInfo, getDuration({seconds: 10}));
    };
    chrome.runtime.onStartup.addListener(keepHopeAlive);
    keepHopeAlive();
    const stopListening = () => {
        clearInterval(intervalId);
        chrome.runtime.onStartup.removeListener(keepHopeAlive);
    };
    return stopListening;
}
