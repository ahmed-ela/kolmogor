import Foundation
import WebKit

/// Automatic cookie-consent / CMP overlay blocker and auto-rejector for human browsing tabs.
/// Strictly isolated to its own WKContentWorld and never installed on model inference,
/// background tool, or dedicated provider sign-in / OAuth tabs.
enum BrowserCookieConsentBlocker {
    @MainActor static let contentWorld = WKContentWorld.world(name: "com.ahmedelamin.Kolmogor.CookieConsent")
    static let messageHandlerName = "kolmogorCookieConsent"

    /// Third-party CMP delivery URL patterns safe to block via WebKit's WKContentRuleList
    /// when cookie-banner blocking is enabled for the top site.
    /// Every pattern MUST avoid regex `|` disjunctions for WebKit's DFA compiler.
    static let thirdPartyCMPURLFilters: [String] = [
        // ConsentManager.net (Playwire / monkeytype.com CCPA & IAB TCF modal walls)
        "^https?://[^/]*\\.consentmanager\\.net/",
        "^https?://consentmanager\\.net/",
        // Google Funding Choices CMP overlay (separate from accounts.google.com / google.com)
        "^https?://fundingchoicesmessages\\.google\\.com/",
        // Quantcast Choice CMP
        "^https?://quantcast\\.mgr\\.consensu\\.org/",
        "^https?://cmp\\.quantcast\\.com/",
        // Cookiebot CMP
        "^https?://consent\\.cookiebot\\.com/",
        "^https?://consentcdn\\.cookiebot\\.com/",
        // OneTrust banner loader scripts
        "^https?://cdn\\.cookielaw\\.org/scripttemplates/",
        "^https?://geolocation\\.onetrust\\.com/",
        // Didomi CMP
        "^https?://sdk\\.privacy-center\\.org/",
        // Usercentrics CMP
        "^https?://app\\.usercentrics\\.eu/",
        "^https?://web\\.cmp\\.usercentrics\\.eu/",
        // CookieYes, Osano, Iubenda CS, Termly, TrustArc, Cookie-Script, Axeptio
        "^https?://cdn-cookieyes\\.com/",
        "^https?://cmp\\.osano\\.com/",
        "^https?://cdn\\.iubenda\\.com/cs/",
        "^https?://app\\.termly\\.io/embed",
        "^https?://consent\\.trustarc\\.com/",
        "^https?://cdn\\.cookie-script\\.com/",
        "^https?://static\\.axept\\.io/"
    ]

    @MainActor
    static func userScript(optOutHosts: Set<String>) -> WKUserScript {
        WKUserScript(
            source: scriptSource(optOutHosts: optOutHosts),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: contentWorld
        )
    }

    static func scriptSource(optOutHosts: Set<String>) -> String {
        let normalized = optOutHosts.compactMap(BrowserCookieRules.normalizedHost).sorted()
        let encodedHosts: String
        if let data = try? JSONSerialization.data(withJSONObject: normalized, options: []),
           let json = String(data: data, encoding: .utf8) {
            encodedHosts = json
        } else {
            encodedHosts = "[]"
        }

        return """
        (() => {
          'use strict';
          if (window.__kolmogorCookieConsentInstalled) return;
          window.__kolmogorCookieConsentInstalled = true;

          if (location.protocol !== 'http:' && location.protocol !== 'https:') return;

          const OPT_OUT_HOSTS = new Set(\(encodedHosts));
          const normalizeHost = (raw) => {
            if (typeof raw !== 'string') return '';
            return raw.trim().toLowerCase().replace(/\\.+$/, '');
          };
          const currentHost = normalizeHost(location.hostname);
          let topHost = currentHost;
          try {
            if (window.top && window.top !== window) {
              topHost = normalizeHost(window.top.location.hostname) || currentHost;
            }
          } catch (_) {
            try {
              if (document.referrer) topHost = normalizeHost(new URL(document.referrer).hostname) || currentHost;
            } catch (_) {}
          }
          if (OPT_OUT_HOSTS.has(currentHost) || OPT_OUT_HOSTS.has(topHost)) return;

          const PREHIDE_ID = 'kolmogor-cmp-prehide';
          const PREHIDE_SELECTORS = [
            '#cmpwrapper', '#cmpbox', '#cmpbox2',
            '#onetrust-consent-sdk', '#CybotCookiebotDialog', '#CybotCookiebotDialogBodyUnderlay',
            '.qc-cmp2-container', '#didomi-host', '.fc-consent-root', '#usercentrics-root',
            'div[id^="sp_message_container_"]', '.osano-cm-window', '.cky-consent-container',
            '.cky-overlay', '.cmplz-cookiebanner', '#iubenda-cs-banner',
            '#truste-consent-track', '#truste-consent-required', '#cookiescript_injected',
            '#axeptio_overlay', '#hs-eu-cookie-confirmation', '#shopify-pc__banner'
          ].join(',');

          const installPrehide = () => {
            if (document.getElementById(PREHIDE_ID)) return;
            const target = document.head || document.documentElement;
            if (!target) return;
            const style = document.createElement('style');
            style.id = PREHIDE_ID;
            style.textContent = PREHIDE_SELECTORS + '{opacity:0 !important;pointer-events:none !important;}';
            target.appendChild(style);
          };
          const removePrehide = () => {
            const el = document.getElementById(PREHIDE_ID);
            if (el) el.remove();
          };
          installPrehide();
          setTimeout(removePrehide, 1800);

          const clicked = new WeakSet();
          const twoStepTriggered = new Set();
          let dismissedCount = 0;
          let notified = false;
          const MAX_DISMISSALS = 4;

          const notifySwift = (cmp) => {
            if (notified) return;
            notified = true;
            try {
              window.webkit?.messageHandlers?.['\(messageHandlerName)']?.postMessage({
                kind: 'dismissed',
                cmp: String(cmp || 'generic'),
                host: topHost || currentHost
              });
            } catch (_) {}
          };

          const isVisible = (el) => {
            if (!el || el.nodeType !== 1) return false;
            try {
              const style = getComputedStyle(el);
              if (style.display === 'none' || style.visibility === 'hidden') return false;
              const rect = el.getBoundingClientRect();
              return rect.width > 0 && rect.height > 0;
            } catch (_) {
              return false;
            }
          };

          const cleanLabel = (el) => {
            if (!el) return '';
            const raw = (el.innerText || el.textContent || el.getAttribute?.('aria-label') || el.getAttribute?.('title') || el.value || '');
            return raw
              .replace(/[\\u2713\\u2714\\u2715\\u2716\\u2717\\u2718\\u00d7\\u2611\\u2612]/g, ' ')
              .replace(/\\s+/g, ' ')
              .trim()
              .toLowerCase();
          };

          const EXACT_REJECT_LABELS = new Set([
            'reject all', 'reject', 'reject cookies', 'reject all cookies',
            'reject optional', 'reject optional cookies',
            'reject non-essential', 'reject non-essential cookies',
            'reject additional cookies', 'reject unnecessary cookies',
            'decline all', 'decline', 'decline cookies', 'decline all cookies',
            'deny all', 'deny', 'deny cookies',
            'refuse all', 'refuse', 'disagree', 'i disagree',
            'do not accept', 'do not consent', 'do not agree',
            'do not sell', 'do not sell or share', 'do not sell my personal information',
            'do not sell or share my personal information',
            'opt out', 'opt-out', 'opt out of all',
            'necessary only', 'essential only', 'only necessary', 'only essential',
            'only necessary cookies', 'only essential cookies',
            'strictly necessary only', 'use necessary cookies only',
            'accept necessary only', 'accept essential only', 'allow essential cookies',
            'continue without accepting', 'continue without agreeing',
            'continue without consenting', 'save without accepting'
          ]);

          const isRejectLabel = (text) => {
            if (!text || text.length > 64) return false;
            return EXACT_REJECT_LABELS.has(text);
          };

          const triggerClick = (el, cmpName) => {
            if (!el || clicked.has(el) || dismissedCount >= MAX_DISMISSALS) return false;
            clicked.add(el);
            dismissedCount += 1;
            try { el.click(); } catch (_) {
              try {
                el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window }));
              } catch (_) {}
            }
            notifySwift(cmpName);
            setTimeout(() => {
              removePrehide();
              unlockScrollIfOrphaned();
            }, 60);
            setTimeout(unlockScrollIfOrphaned, 300);
            return true;
          };

          const unlockScrollIfOrphaned = () => {
            try {
              const modals = document.querySelectorAll('[role="dialog"],[role="alertdialog"],[aria-modal="true"]');
              for (const m of modals) {
                if (isVisible(m)) return;
              }
              for (const node of [document.documentElement, document.body]) {
                if (!node) continue;
                const st = getComputedStyle(node);
                if (st.overflow === 'hidden' || st.overflowY === 'hidden') {
                  if (node.style.overflow === 'hidden' || node.style.overflowY === 'hidden' ||
                      /(?:cmp|cookie|consent|onetrust|didomi|qc-cmp|sp-message)/i.test(node.className || '')) {
                    node.style.setProperty('overflow', 'auto', 'important');
                    node.style.setProperty('overflow-y', 'auto', 'important');
                  }
                }
              }
            } catch (_) {}
          };

          const collectRoots = () => {
            const roots = [document];
            const seen = new Set([document]);
            const queue = [document];
            let scanned = 0;
            while (queue.length > 0 && scanned < 24) {
              const root = queue.shift();
              scanned += 1;
              let hosts = [];
              try {
                hosts = root.querySelectorAll(
                  '#cmpwrapper,#usercentrics-root,#transcend-consent-manager,[id*="cmp" i],[id*="consent" i],[id*="cookie" i],[class*="cmp" i],[class*="consent" i]'
                );
              } catch (_) {}
              for (const h of hosts) {
                if (h && h.shadowRoot && !seen.has(h.shadowRoot)) {
                  seen.add(h.shadowRoot);
                  roots.push(h.shadowRoot);
                  queue.push(h.shadowRoot);
                }
              }
            }
            return roots;
          };

          const queryFirstVisible = (roots, selectors) => {
            for (const sel of selectors) {
              for (const root of roots) {
                let matches = [];
                try { matches = root.querySelectorAll(sel); } catch (_) {}
                for (const el of matches) {
                  if (isVisible(el) && !clicked.has(el)) return el;
                }
              }
            }
            return null;
          };

          const findRejectButtonIn = (container) => {
            if (!container) return null;
            let controls = [];
            try {
              controls = container.querySelectorAll('button,a[role="button"],a[class*="btn" i],a[class*="button" i],a[class*="cmpboxbtn" i],input[type="button"],input[type="submit"],[role="button"]');
            } catch (_) {}
            for (const el of controls) {
              if (!isVisible(el) || clicked.has(el)) continue;
              if (isRejectLabel(cleanLabel(el))) return el;
            }
            return null;
          };

          const KNOWN_DIRECT = [
            { cmp: 'consentmanager', selectors: ['.cmpboxbtnno', '.cmpboxbtnreject', '#cmpbntnotxt', 'a.cmpboxbtnno', '[data-cmp-action="reject"]'] },
            { cmp: 'onetrust', selectors: ['#onetrust-reject-all-handler', '.ot-pc-refuse-all-handler'] },
            { cmp: 'cookiebot', selectors: ['#CybotCookiebotDialogBodyButtonDecline', '#CybotCookiebotDialogBodyLevelButtonLevelOptinDeclineAll', '#CybotCookiebotDialogBodyLevelButtonDecline'] },
            { cmp: 'didomi', selectors: ['#didomi-notice-disagree-button', '.didomi-continue-without-agreeing'] },
            { cmp: 'funding-choices', selectors: ['.fc-cta-do-not-consent'] },
            { cmp: 'usercentrics', selectors: ['[data-testid="uc-deny-all-button"]', '[data-testid="uc-reject-all-button"]'] },
            { cmp: 'sourcepoint', selectors: ['.sp_choice_type_13', '.sp_choice_type_REJECT_ALL', 'button[title*="Reject" i]', 'button[aria-label*="Reject" i]'] },
            { cmp: 'cookieyes', selectors: ['.cky-btn-reject'] },
            { cmp: 'osano', selectors: ['.osano-cm-denyAll', '.osano-cm-deny'] },
            { cmp: 'complianz', selectors: ['.cmplz-deny'] },
            { cmp: 'iubenda', selectors: ['.iubenda-cs-reject-btn'] },
            { cmp: 'trustarc', selectors: ['#truste-consent-required', '.rejectAll', '.declineButton'] },
            { cmp: 'cookie-script', selectors: ['#cookiescript_reject'] },
            { cmp: 'klaro', selectors: ['.klaro .cn-decline', '.klaro .cm-btn-decline'] },
            { cmp: 'borlabs', selectors: ['._brlbs-refuse-btn', '[data-cookie-refuse]'] },
            { cmp: 'termly', selectors: ['[data-tid="banner-decline"]'] },
            { cmp: 'ketch', selectors: ['[data-testid="ketch-reject-all"]'] },
            { cmp: 'transcend', selectors: ['[data-testid="reject-all"]', 'button[data-tracking-consent="reject"]'] },
            { cmp: 'civic', selectors: ['#ccc-reject-settings'] },
            { cmp: 'axeptio', selectors: ['#axeptio_btn_dismiss'] },
            { cmp: 'hubspot', selectors: ['#hs-eu-decline-button'] },
            { cmp: 'shopify', selectors: ['#shopify-pc__banner__btn-decline'] }
          ];

          const KNOWN_TWO_STEP = [
            { cmp: 'consentmanager', open: ['.cmpboxbtncustom', '.cmpboxbtnsettings'], confirm: ['.cmpboxbtnno', '.cmpboxbtnreject', '#cmpbntnotxt'] },
            { cmp: 'onetrust', open: ['#onetrust-pc-btn-handler'], confirm: ['.ot-pc-refuse-all-handler', '.save-preference-btn-handler'] },
            { cmp: 'funding-choices', open: ['.fc-cta-manage-options'], confirm: ['.fc-confirm-choices'] },
            { cmp: 'usercentrics', open: ['[data-testid="uc-more-button"]'], confirm: ['[data-testid="uc-deny-all-button"]', '[data-testid="uc-reject-all-button"]'] }
          ];

          const CONSENT_ATTR_RE = /(?:cookie|consent|gdpr|ccpa|cmpbox|cmpwrapper|onetrust|cookiebot|qc-cmp|didomi|usercentrics|privacy[-_ ]?(?:banner|modal|dialog|notice|popup|consent|settings|preferences))/i;
          const CONSENT_TEXT_RE = /(?:cookies?|store and\\/or access information|opt out from selling|personal information|your privacy|privacy choices|ccpa|gdpr|targeted advertising)/i;

          const looksLikeConsentContainer = (el) => {
            if (!el || el === document.body || el === document.documentElement || !isVisible(el)) return false;
            if (el.querySelector('input[type="password"]')) return false;
            const meta = [el.id || '', typeof el.className === 'string' ? el.className : '', el.getAttribute?.('aria-label') || ''].join(' ');
            const text = (el.innerText || el.textContent || '').trim();
            if (!text || text.length > 12000) return false;
            if (CONSENT_ATTR_RE.test(meta) && CONSENT_TEXT_RE.test(text)) return true;
            const role = (el.getAttribute?.('role') || '').toLowerCase();
            const isModalAttr = role === 'dialog' || role === 'alertdialog' || el.getAttribute?.('aria-modal') === 'true';
            const pos = getComputedStyle(el).position;
            const isOverlay = isModalAttr || pos === 'fixed' || pos === 'sticky';
            if (isOverlay && CONSENT_TEXT_RE.test(text)) return true;
            return false;
          };

          const scanAndReject = () => {
            if (dismissedCount >= MAX_DISMISSALS) return true;
            const roots = collectRoots();

            // 1. Direct known CMP reject buttons (including inside Shadow DOMs)
            for (const rule of KNOWN_DIRECT) {
              const btn = queryFirstVisible(roots, rule.selectors);
              if (btn) {
                return triggerClick(btn, rule.cmp);
              }
            }

            // 2. ConsentManager & Quantcast labeled buttons inside their container
            for (const [cmp, sel] of [['consentmanager', '#cmpbox,#cmpbox2,#cmpwrapper'], ['quantcast', '.qc-cmp2-container']]) {
              for (const root of roots) {
                let containers = [];
                try { containers = root.querySelectorAll(sel); } catch (_) {}
                for (const c of containers) {
                  if (!isVisible(c)) continue;
                  const btn = findRejectButtonIn(c);
                  if (btn) return triggerClick(btn, cmp);
                  if (c.shadowRoot) {
                    const sBtn = findRejectButtonIn(c.shadowRoot);
                    if (sBtn) return triggerClick(sBtn, cmp);
                  }
                }
              }
            }

            // 3. Strictly-scoped generic cookie / CCPA / GDPR dialog reject buttons
            for (const root of roots) {
              let candidates = [];
              try {
                candidates = root.querySelectorAll('[role="dialog"],[role="alertdialog"],[aria-modal="true"],[id*="cookie" i],[id*="consent" i],[id*="cmp" i],[class*="cookie" i],[class*="consent" i],[class*="cmp" i],[id*="privacy" i],[class*="privacy" i]');
              } catch (_) {}
              for (const c of candidates) {
                if (!looksLikeConsentContainer(c)) continue;
                const btn = findRejectButtonIn(c);
                if (btn) return triggerClick(btn, 'generic');
              }
            }

            // 4. Two-step known CMP preference drawers (Manage -> Reject All)
            for (const rule of KNOWN_TWO_STEP) {
              if (twoStepTriggered.has(rule.cmp)) {
                const confirmBtn = queryFirstVisible(roots, rule.confirm);
                if (confirmBtn) return triggerClick(confirmBtn, rule.cmp);
                continue;
              }
              const openBtn = queryFirstVisible(roots, rule.open);
              if (openBtn) {
                twoStepTriggered.add(rule.cmp);
                try { openBtn.click(); } catch (_) {}
                setTimeout(scanAndReject, 150);
                return false;
              }
            }

            return false;
          };

          let debounceTimer = null;
          const scheduleScan = () => {
            if (dismissedCount >= MAX_DISMISSALS) return;
            if (debounceTimer) return;
            debounceTimer = setTimeout(() => {
              debounceTimer = null;
              scanAndReject();
            }, 120);
          };

          const startObserver = () => {
            installPrehide();
            scanAndReject();
            const rootNode = document.documentElement || document.body;
            if (!rootNode || typeof MutationObserver !== 'function') return;
            const observer = new MutationObserver(scheduleScan);
            observer.observe(rootNode, { childList: true, subtree: true });
            setTimeout(() => {
              observer.disconnect();
              removePrehide();
            }, 15000);
          };

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', startObserver, { once: true });
          } else {
            startObserver();
          }
          window.addEventListener('load', scheduleScan, { once: true });
        })();
        """
    }
}
