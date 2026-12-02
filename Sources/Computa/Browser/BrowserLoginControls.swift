import AppKit
import LocalAuthentication
import UniformTypeIdentifiers
import WebKit

@MainActor
enum BrowserLoginControls {
    static func chooseCSV(in window: NSWindow) async -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Import Logins"
        panel.message = "Choose the CSV exported from Chrome Password Manager. Logins are stored in Kolmogor’s local Keychain items."
        return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
    }

    struct Page {
        let tabID: UUID
        let document: UUID
        let origin: String
        let view: WKWebView
    }

    static func selectedPage(in state: AppState) -> Page? {
        guard !state.approvalGateBlocksInteraction, state.presentedSheet == nil, state.shouldPresentBrowserPane,
              let id = state.workspaceTabs.showsPrimaryBrowser ? state.displayedBrowserTab?.id : state.browserSession.selectedTabID,
              let tab = state.browserSession.workspaceBrowserTabs.first(where: { $0.id == id }),
              let view = state.browserSession.webView(for: id), !view.isLoading, view.hasOnlySecureContent,
              let origin = BrowserSavedLogins.origin(for: view.url) else { return nil }
        return Page(tabID: id, document: tab.documentID, origin: origin, view: view)
    }

    private static func chooseAccount(_ accounts: [String], _ origin: String, _ window: NSWindow) async -> String? {
        let alert = NSAlert()
        alert.messageText = "Fill saved login for " + origin + "?"
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26))
        for account in accounts {
            picker.menu?.addItem(NSMenuItem(title: account.isEmpty ? "(No username)" : account, action: nil, keyEquivalent: ""))
        }
        picker.selectItem(at: 0)
        alert.accessoryView = picker
        alert.addButton(withTitle: "Fill Login")
        alert.addButton(withTitle: "Cancel")
        guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn,
              accounts.indices.contains(picker.indexOfSelectedItem) else { return nil }
        return accounts[picker.indexOfSelectedItem]
    }

    static let loginMonitorHandlerName = "kolmogorLogin"

    static func fill(in state: AppState, window: NSWindow) async {
        guard let vault = state.browserSession.savedLoginsVault else { return }
        do {
            try await fillSelectedPage(in: window, selectedPage: {
                guard NSApp.isActive, window.isKeyWindow else { return nil }
                return selectedPage(in: state)
            }, vault: vault,
                choose: { accounts, origin, win in
                    if accounts.count == 1 { return accounts[0] }
                    return await chooseAccount(accounts, origin, win)
                }, authenticate: { _ in true })
        } catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) {
            return
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn’t fill saved login"
            alert.informativeText = (error as? BrowserSavedLogins.Failure)?.localizedDescription ?? "Unlock your Mac and try again."
            await alert.beginSheetModal(for: window)
        }
    }

    /// One-click inline autofill from the browser chrome after the user selects a saved account.
    /// Enforces exact HTTPS origin, top-frame, single-password, non-new-password, and same-origin form action checks.
    static func fillAccount(_ username: String, on page: Page, vault: BrowserSavedLogins) async throws {
        guard !page.view.isLoading, page.view.hasOnlySecureContent,
              BrowserSavedLogins.origin(for: page.view.url) == page.origin else {
            throw BrowserSavedLogins.Failure.changed
        }
        let password = try vault.password(for: username, at: page.origin)
        let applied = try await page.view.callAsyncJavaScript("""
            if (window.top !== window || !isSecureContext || location.origin !== origin) return false;
            const visible = el => {
                if (!el || el.disabled || el.readOnly || el.closest('[inert]')) return false;
                if (el.checkVisibility && !el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) return false;
                const style = getComputedStyle(el), rect = el.getBoundingClientRect();
                return style.visibility === 'visible' && style.opacity !== '0' && rect.width > 0 && rect.height > 0;
            };
            const sameOriginForm = form => {
                if (!form) return true;
                try {
                    if (new URL(form.getAttribute('action') || location.href, location.href).origin !== origin) return false;
                    if (Array.from(form.elements).some(el => el.hasAttribute('formaction')
                        && new URL(el.formAction, location.href).origin !== origin)) return false;
                } catch { return false; }
                return true;
            };
            const isUsernameHint = el => {
                const ac = (el.autocomplete || '').toLowerCase().split(/\\s+/);
                if (el.type === 'email' || ac.includes('username') || ac.includes('email')) return true;
                const hint = [el.name, el.id, el.placeholder, el.getAttribute('aria-label')].filter(Boolean).join(' ');
                return /user(name)?|e[-_]?mail|log[-_]?in|account|identifier|handle/i.test(hint);
            };
            const fields = Array.from(document.querySelectorAll('input')).filter(visible);
            const passwords = fields.filter(el => el.type === 'password');
            if (passwords.length > 1 || passwords.some(el => (el.autocomplete || '').toLowerCase().split(/\\s+/).includes('new-password'))) return false;
            const secret = passwords[0] || null;
            const textTypes = new Set(['text', 'email', 'tel']);
            let candidates = fields.filter(el => textTypes.has(el.type)
                && (!secret || (secret.form === el.form && (el.compareDocumentPosition(secret) & Node.DOCUMENT_POSITION_FOLLOWING)))
                && isUsernameHint(el));
            if (secret && candidates.length === 0 && secret.form) {
                const formTextInputs = fields.filter(el => textTypes.has(el.type)
                    && el.form === secret.form
                    && (el.compareDocumentPosition(secret) & Node.DOCUMENT_POSITION_FOLLOWING));
                if (formTextInputs.length === 1) candidates = formTextInputs;
            }
            if ((!secret && (candidates.length !== 1 || !username)) || candidates.length > 1) return false;
            const user = candidates[0] || null;
            if (!secret && user) {
                const ac = (user.autocomplete || '').toLowerCase().split(/\\s+/);
                const contextHint = [location.pathname, document.title, user.form?.id, user.form?.className].filter(Boolean).join(' ');
                if (!ac.includes('username') && !/sign[-_\\s]?in|log[-_\\s]?in|auth|account/i.test(contextHint)) return false;
            }
            const form = (secret || user)?.form || null;
            if (!sameOriginForm(form)) return false;
            const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
            if (user && username) set.call(user, username);
            if (secret) set.call(secret, password);
            for (const el of [user, secret].filter(Boolean)) {
                el.dispatchEvent(new Event('input', {bubbles:true}));
                el.dispatchEvent(new Event('change', {bubbles:true}));
            }
            globalThis.__kolmogorLastAutofilled = { origin, username, password };
            return true;
            """, arguments: ["origin": page.origin, "username": username, "password": password], in: nil, contentWorld: .defaultClient)
        guard applied as? Bool == true else { throw BrowserSavedLogins.Failure.form }
    }

    /// Isolated `.defaultClient` page script for human browser tabs.
    /// Detects sign-in forms & field focus for one-click autofill, and captures submitted credentials
    /// (both classic form submits and SPA button/Enter logins) to offer Save / Update prompts.
    static let loginMonitorScript = """
    (() => {
        if (window.top !== window || !isSecureContext || location.protocol !== 'https:') return;
        const handler = window.webkit?.messageHandlers?.kolmogorLogin;
        if (!handler) return;

        const visible = el => {
            if (!el || el.disabled || el.readOnly || el.closest('[inert]')) return false;
            if (el.checkVisibility && !el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) return false;
            const style = getComputedStyle(el), rect = el.getBoundingClientRect();
            return style.visibility === 'visible' && style.opacity !== '0' && rect.width > 0 && rect.height > 0;
        };

        const sameOriginForm = form => {
            if (!form) return true;
            try {
                if (new URL(form.getAttribute('action') || location.href, location.href).origin !== location.origin) return false;
                if (Array.from(form.elements).some(el => el.hasAttribute('formaction')
                    && new URL(el.formAction, location.href).origin !== location.origin)) return false;
            } catch { return false; }
            return true;
        };

        const isUsernameHint = el => {
            const ac = (el.autocomplete || '').toLowerCase().split(/\\s+/);
            if (el.type === 'email' || ac.includes('username') || ac.includes('email')) return true;
            const hint = [el.name, el.id, el.placeholder, el.getAttribute('aria-label')].filter(Boolean).join(' ');
            return /user(name)?|e[-_]?mail|log[-_]?in|account|identifier|handle/i.test(hint);
        };

        const textTypes = new Set(['text', 'email', 'tel']);

        const findAutofillTargets = () => {
            const fields = Array.from(document.querySelectorAll('input')).filter(visible);
            const passwords = fields.filter(el => el.type === 'password');
            if (passwords.length > 1 || passwords.some(el => (el.autocomplete || '').toLowerCase().split(/\\s+/).includes('new-password'))) {
                return { user: null, secret: null };
            }
            const secret = passwords[0] || null;
            let candidates = fields.filter(el => textTypes.has(el.type)
                && (!secret || (secret.form === el.form && (el.compareDocumentPosition(secret) & Node.DOCUMENT_POSITION_FOLLOWING)))
                && isUsernameHint(el));
            if (secret && candidates.length === 0 && secret.form) {
                const formTextInputs = fields.filter(el => textTypes.has(el.type)
                    && el.form === secret.form
                    && (el.compareDocumentPosition(secret) & Node.DOCUMENT_POSITION_FOLLOWING));
                if (formTextInputs.length === 1) candidates = formTextInputs;
            }
            if (candidates.length > 1) return { user: null, secret: null };
            let user = candidates[0] || null;
            if (!secret && user) {
                const ac = (user.autocomplete || '').toLowerCase().split(/\\s+/);
                const contextHint = [location.pathname, document.title, user.form?.id, user.form?.className].filter(Boolean).join(' ');
                if (!ac.includes('username') && !/sign[-_\\s]?in|log[-_\\s]?in|auth|account/i.test(contextHint)) {
                    user = null;
                }
            }
            const form = (secret || user)?.form || null;
            if ((secret || user) && !sameOriginForm(form)) return { user: null, secret: null };
            return { user, secret };
        };

        let lastHasLoginForm = null;
        const postFormState = (focusedKind = null) => {
            const { user, secret } = findAutofillTargets();
            const hasLoginForm = Boolean(user || secret);
            if (focusedKind === null && hasLoginForm === lastHasLoginForm) return;
            lastHasLoginForm = hasLoginForm;
            handler.postMessage({
                kind: 'formState',
                origin: location.origin,
                hasLoginForm,
                focusedLoginField: focusedKind !== null,
                focusedFieldKind: focusedKind || ''
            });
        };

        let scanTimer = null;
        const scheduleScan = () => {
            if (scanTimer !== null) return;
            scanTimer = setTimeout(() => {
                scanTimer = null;
                postFormState(null);
            }, 180);
        };

        let trackedUsername = '';
        let trackedPassword = '';
        let lastSubmittedKey = '';
        let lastSubmittedAt = 0;

        const findUsernameNear = (passwordEl, scopeRoot) => {
            const root = passwordEl?.form || scopeRoot || document;
            const inputs = Array.from(root.querySelectorAll('input')).filter(el =>
                el !== passwordEl && textTypes.has(el.type) && visible(el) && el.value && el.value.trim().length > 0
            );
            const hinted = inputs.filter(isUsernameHint);
            if (hinted.length > 0) return hinted[hinted.length - 1].value.trim();
            if (passwordEl && passwordEl.form) {
                const preceding = inputs.filter(el => (el.compareDocumentPosition(passwordEl) & Node.DOCUMENT_POSITION_FOLLOWING));
                if (preceding.length === 1) return preceding[0].value.trim();
            }
            return '';
        };

        const extractCredentials = (scopeRoot) => {
            const root = scopeRoot || document;
            const allInputs = Array.from(root.querySelectorAll('input'));
            const passwords = allInputs.filter(el => el.type === 'password' && visible(el) && el.value && el.value.length > 0);
            let password = '';
            let passwordEl = null;
            if (passwords.length === 1) {
                passwordEl = passwords[0];
                password = passwordEl.value;
            } else if (passwords.length === 2 && passwords[0].value === passwords[1].value) {
                // Sign-up / create-account form with password + confirm password matching.
                passwordEl = passwords[0];
                password = passwordEl.value;
            } else if (passwords.length === 0 && trackedPassword.length > 0) {
                password = trackedPassword;
            } else {
                return null;
            }
            const form = passwordEl?.form || (scopeRoot instanceof HTMLFormElement ? scopeRoot : null);
            if (form && !sameOriginForm(form)) return null;
            const username = findUsernameNear(passwordEl, form || document) || trackedUsername;
            return { username, password };
        };

        const reportSubmission = (scopeRoot) => {
            const creds = extractCredentials(scopeRoot);
            if (!creds || !creds.password) {
                // Two-step login Step 1: remember entered username for this origin.
                const root = scopeRoot || document;
                const { user, secret } = findAutofillTargets();
                if (!secret && user && user.value && user.value.trim().length > 0) {
                    const u = user.value.trim();
                    trackedUsername = u;
                    handler.postMessage({ kind: 'usernameEntered', origin: location.origin, username: u });
                } else if (trackedUsername) {
                    const pwInputs = Array.from(root.querySelectorAll('input[type="password"]')).filter(visible);
                    if (pwInputs.length === 0) {
                        handler.postMessage({ kind: 'usernameEntered', origin: location.origin, username: trackedUsername });
                    }
                }
                return;
            }
            const autofilled = globalThis.__kolmogorLastAutofilled;
            if (autofilled && autofilled.origin === location.origin
                && autofilled.username === creds.username && autofilled.password === creds.password) {
                return;
            }
            const now = Date.now();
            const key = `${location.origin}\\u0000${creds.username}\\u0000${creds.password}`;
            if (key === lastSubmittedKey && now - lastSubmittedAt < 2500) return;
            lastSubmittedKey = key;
            lastSubmittedAt = now;
            handler.postMessage({
                kind: 'credentialSubmitted',
                origin: location.origin,
                username: creds.username,
                password: creds.password
            });
        };

        document.addEventListener('focusin', event => {
            const target = event.target;
            if (!(target instanceof HTMLInputElement)) return;
            const { user, secret } = findAutofillTargets();
            if (target === secret) postFormState('password');
            else if (target === user) postFormState('username');
        }, true);

        document.addEventListener('input', event => {
            const target = event.target;
            if (!(target instanceof HTMLInputElement)) return;
            if (target.type === 'password') {
                trackedPassword = target.value || '';
            } else if (textTypes.has(target.type) && isUsernameHint(target)) {
                trackedUsername = (target.value || '').trim();
            }
        }, true);

        document.addEventListener('submit', event => {
            const form = event.target instanceof HTMLFormElement ? event.target : null;
            reportSubmission(form || document);
        }, true);

        document.addEventListener('keydown', event => {
            if (event.key !== 'Enter') return;
            const target = event.target;
            if (!(target instanceof HTMLInputElement)) return;
            if (target.type === 'password' && target.value) {
                reportSubmission(target.form || document);
            } else if (textTypes.has(target.type) && isUsernameHint(target) && target.value) {
                trackedUsername = target.value.trim();
                handler.postMessage({ kind: 'usernameEntered', origin: location.origin, username: trackedUsername });
            }
        }, true);

        document.addEventListener('click', event => {
            const target = event.target;
            if (!(target instanceof Element)) return;
            const button = target.closest('button, input[type="submit"], input[type="button"], [role="button"]');
            if (!button) return;
            const form = button.closest('form');
            const root = form || document;
            const hasPassword = Array.from(root.querySelectorAll('input[type="password"]')).some(el => visible(el) && el.value && el.value.length > 0);
            if (hasPassword) {
                reportSubmission(root);
            } else if (trackedUsername) {
                const { user, secret } = findAutofillTargets();
                if (!secret && user && user.value && user.value.trim().length > 0) {
                    trackedUsername = user.value.trim();
                    handler.postMessage({ kind: 'usernameEntered', origin: location.origin, username: trackedUsername });
                }
            }
        }, true);

        if (document.documentElement) {
            const observer = new MutationObserver(scheduleScan);
            observer.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['type', 'hidden', 'style', 'class'] });
        }
        postFormState(null);
        window.addEventListener('load', () => postFormState(null), { once: true });
    })();
    """

    static func fillSelectedPage(in window: NSWindow, selectedPage: () -> Page?, vault: BrowserSavedLogins,
                                 choose: ([String], String, NSWindow) async -> String?,
                                 authenticate: (String) async throws -> Bool) async throws {
        guard let page = selectedPage(), page.view.window === window else { return }
        let accounts = try vault.accounts(for: page.origin)
        guard !accounts.isEmpty else { throw BrowserSavedLogins.Failure.site }
        // The isolated world's marker belongs to this document, including during same-origin navigation.
        let marker = UUID().uuidString
        let marked = try await page.view.callAsyncJavaScript("""
            if (!isSecureContext || location.origin !== origin) return false;
            globalThis.kolmogorLoginRequest = marker;
            return true;
            """, arguments: ["origin": page.origin, "marker": marker], in: nil, contentWorld: .defaultClient)
        guard marked as? Bool == true else { throw BrowserSavedLogins.Failure.changed }
        guard let username = await choose(accounts, page.origin, window), accounts.contains(username),
              try await authenticate(page.origin) else { return }
        guard let current = selectedPage(), current.tabID == page.tabID, current.document == page.document,
              current.origin == page.origin, current.view === page.view, current.view.window === window,
              !current.view.isLoading, BrowserSavedLogins.origin(for: current.view.url) == page.origin else {
            throw BrowserSavedLogins.Failure.changed
        }
        let password = try vault.password(for: username, at: page.origin)
        let applied = try await page.view.callAsyncJavaScript("""
            if (window.top !== window || !isSecureContext || location.origin !== origin || globalThis.kolmogorLoginRequest !== marker) return false;
            delete globalThis.kolmogorLoginRequest;
            const visible = el => {
                if (el.disabled || el.readOnly || el.closest('[inert]')) return false;
                if (el.checkVisibility && !el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) return false;
                const style = getComputedStyle(el), rect = el.getBoundingClientRect();
                return style.visibility === 'visible' && style.opacity !== '0' && rect.width > 0 && rect.height > 0;
            };
            const fields = Array.from(document.querySelectorAll('input')).filter(visible);
            const passwords = fields.filter(el => el.type === 'password');
            if (passwords.length > 1 || passwords.some(el => el.autocomplete.split(/\\s+/).includes('new-password'))) return false;
            const secret = passwords[0];
            const candidates = fields.filter(el => ['text','email'].includes(el.type)
                && (!secret || (secret.form === el.form && (el.compareDocumentPosition(secret) & Node.DOCUMENT_POSITION_FOLLOWING)))
                && (el.type === 'email' || el.autocomplete.split(/\\s+/).includes('username')
                    || (secret && /^(user(name)?|email|login)$/i.test(el.name || el.id))));
            if ((!secret && (candidates.length !== 1 || !username)) || candidates.length > 1) return false;
            const user = candidates[0];
            if (user && user.value && user.value !== username) return false;
            if (!secret && user.autocomplete !== 'username' && !/sign.?in|log.?in/i.test(location.pathname + ' ' + (user.form?.id || ''))) return false;
            const form = (secret || user).form;
            if (form && new URL(form.action || location.href, location.href).origin !== origin) return false;
            if (form && Array.from(form.elements).some(el => el.hasAttribute('formaction')
                && new URL(el.formAction, location.href).origin !== origin)) return false;
            const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
            if (user) set.call(user, username);
            if (secret) set.call(secret, password);
            for (const el of [user, secret].filter(Boolean)) {
                el.dispatchEvent(new Event('input', {bubbles:true}));
                el.dispatchEvent(new Event('change', {bubbles:true}));
            }
            return true;
            """, arguments: ["origin": page.origin, "marker": marker, "username": username, "password": password], in: nil, contentWorld: .defaultClient)
        guard applied as? Bool == true else { throw BrowserSavedLogins.Failure.form }
    }
}
