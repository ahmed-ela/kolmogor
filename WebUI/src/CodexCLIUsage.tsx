import { useEffect, useRef, useState } from 'octane';
import { Popover, PopoverContent, PopoverTrigger } from '@octanejs/shadcn/Popover';
import { Button } from '@octanejs/shadcn/Button';
import type { CodexCLIUsageBucket, CodexCLIUsageWindow, ModelProviderSetup } from './types';

export type CodexAccountAction = 'signIn' | 'signOut' | 'switchAccount' | 'stopWaiting';

export function isCodexCLIModel(model: string): boolean {
  const prefix = 'cli/codex/model/';
  const slug = model.slice(prefix.length);
  return model.startsWith(prefix) && slug.length > 0 && slug.length <= 256 && !/[^!-~]/.test(slug);
}

export function quotaLeft(usedPercent: number): number {
  return 100 - Math.max(0, Math.min(100, usedPercent));
}

export function quotaWindowLabel(minutes: number | undefined, slot: 'primary' | 'secondary'): string {
  if (minutes && minutes > 0) {
    for (const [unitMinutes, unit] of [[10080, 'week'], [1440, 'day'], [60, 'hour'], [1, 'minute']] as const) {
      if (minutes % unitMinutes === 0) return `${minutes / unitMinutes}-${unit} window`;
    }
  }
  return slot === 'primary' ? 'Primary window' : 'Secondary window';
}

function resetMillis(window: CodexCLIUsageWindow): number | undefined {
  const time = (window.resetsAt ?? 0) * 1000;
  return time > 0 && time <= 8.64e15 ? time : undefined;
}

export function quotaSummary(buckets: CodexCLIUsageBucket[] | undefined, now: number) {
  let remaining: number | undefined;
  let nextReset = Infinity;
  for (const { primary, secondary } of buckets ?? []) {
    for (const window of [primary, secondary]) {
      if (!window) continue;
      const reset = resetMillis(window) ?? Infinity;
      if (reset <= now) continue;
      remaining = Math.min(remaining ?? 100, quotaLeft(window.usedPercent));
      nextReset = Math.min(nextReset, reset);
    }
  }
  return { remaining, nextReset };
}

const resetFormat = new Intl.DateTimeFormat(undefined, {
  month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit',
});

function QuotaWindow({ window, slot, now }: {
  window: CodexCLIUsageWindow;
  slot: 'primary' | 'secondary';
  now: number;
}) {
  const remaining = quotaLeft(window.usedPercent);
  const reset = resetMillis(window);
  const expired = reset !== undefined && reset <= now;
  return (
    <li className="codex-quota-window">
      <div className="codex-quota-row">
        <span>{quotaWindowLabel(window.windowDurationMins, slot)}</span>
        {!expired ? <strong className={remaining <= 10 ? 'tone-orange' : ''}>{remaining}% left</strong> : null}
      </div>
      <span className="codex-quota-detail">{expired ? 'Reset time passed. Refresh for current usage.'
        : reset !== undefined ? `Resets ${resetFormat.format(reset)}` : 'Reset time unavailable'}</span>
    </li>
  );
}

export function CodexCLIUsage({
  buckets, refreshing, blocked, onRefresh, onManualRefresh = onRefresh, onInspect,
  name = 'Codex', unavailable, supported = true,
  setup, canManageAccount = false, onAccountAction,
}: {
  onManualRefresh?: () => void;
  onInspect?: () => void;
  name?: string;
  unavailable?: string;
  supported?: boolean;
  buckets?: CodexCLIUsageBucket[];
  refreshing: boolean;
  blocked: boolean;
  onRefresh: () => void;
  setup?: ModelProviderSetup;
  canManageAccount?: boolean;
  onAccountAction?: (operation: CodexAccountAction) => void;
}) {
  const [, setClock] = useState(0);
  const now = Date.now();
  const { remaining, nextReset } = quotaSummary(buckets, now);
  const accountStatus = setup?.checkStatus;
  const quotaPaused = accountStatus === 'signInRequired' || accountStatus === 'installRequired' || accountStatus === 'settingUp';
  const hint = accountStatus === 'signInRequired' ? 'Signed out'
    : accountStatus === 'settingUp' ? 'Signing in…'
    : remaining !== undefined ? `${remaining}% left`
    : refreshing ? 'Checking usage…'
    : 'Usage unavailable';
  const needsQuota = remaining === undefined && !blocked && supported && !quotaPaused;
  function refreshMissing() {
    if (needsQuota && !refreshing) onRefresh();
  }
  // Read once when a meter first needs data. A failed read can be retried on hover or focus.
  useEffect(refreshMissing, [needsQuota]);
  useEffect(() => {
    if (!Number.isFinite(nextReset)) return;
    const timeout = setTimeout(() => setClock(Date.now()),
      Math.min(0x7fffffff, Math.max(0, nextReset - Date.now())));
    return () => clearTimeout(timeout);
  }, [nextReset, now]);

  const showAccountControls = Boolean(onAccountAction) && accountStatus !== 'installRequired';
  const accountDisabled = blocked || !canManageAccount || accountStatus === 'checking';

  return (
    <Popover onOpenChange={(open: boolean) => { if (open && supported && !blocked && !refreshing && !quotaPaused) onRefresh(); }}>
      <PopoverTrigger className="codex-usage-trigger" disabled={blocked} data-hint={hint}
        data-warning={remaining !== undefined && remaining <= 10 ? 'true' : undefined}
        aria-label={`${name} usage, ${hint}`} onPointerEnter={onInspect ?? refreshMissing} onFocus={onInspect ?? refreshMissing}>
        <svg className="codex-usage-ring" width="16" height="16" viewBox="0 0 16 16" fill="none"
          stroke="currentColor" strokeWidth="2" aria-hidden="true" focusable="false">
          <circle className="codex-usage-track" cx="8" cy="8" r="6"
            strokeDasharray={remaining === undefined ? '2 2' : undefined} />
          {remaining !== undefined && remaining > 0 ? <circle cx="8" cy="8" r="6" pathLength="100"
            strokeDasharray={`${remaining} 100`} strokeLinecap="round" transform="rotate(-90 8 8)" /> : null}
        </svg>
      </PopoverTrigger>
      <PopoverContent className="codex-usage-popover" side="top" align="start" sideOffset={8} aria-label={`${name} usage`}>
        <header className="codex-quota-row">
          <h2>{name} usage</h2>
          {supported && !quotaPaused && <Button variant="ghost" size="sm" disabled={blocked || refreshing} onClick={onManualRefresh}>Refresh</Button>}
        </header>
        <div aria-live="polite" aria-busy={refreshing}>
          {accountStatus === 'settingUp' ? <p className="codex-quota-detail">Finish signing in using Kolmogor’s browser. Your account will connect automatically.</p>
            : accountStatus === 'signInRequired' ? <p className="codex-quota-detail">Signed out of {name}.</p>
            : refreshing ? <p className="codex-quota-detail">Checking {name} quota…</p>
            : !buckets ? <p className="codex-quota-detail">Quota is unavailable. Check your {name} account in the model picker and try again.</p>
            : buckets.length === 0 ? <p className="codex-quota-detail">{unavailable ?? 'Codex CLI did not report any quota windows.'}</p>
            : buckets.map(bucket => (
              <section className="codex-quota-bucket" key={bucket.id}>
                <h3>{bucket.label?.trim() || (bucket.id === 'codex' ? 'Codex' : bucket.id)}</h3>
                <ul>
                  {bucket.primary ? <QuotaWindow slot="primary" window={bucket.primary} now={now} /> : null}
                  {bucket.secondary ? <QuotaWindow slot="secondary" window={bucket.secondary} now={now} /> : null}
                </ul>
              </section>
            ))}
        </div>
        {showAccountControls && onAccountAction ? (
          <footer className="codex-quota-account">
            {accountStatus === 'settingUp' ? (
              <div className="codex-quota-actions">
                <Button variant="outline" size="sm" onClick={() => onAccountAction('stopWaiting')}>Stop waiting</Button>
              </div>
            ) : accountStatus === 'signInRequired' ? (
              <>
                <div className="codex-quota-actions">
                  <Button variant="outline" size="sm" disabled={accountDisabled} onClick={() => onAccountAction('signIn')}>Sign in…</Button>
                </div>
                {!canManageAccount && !blocked ? <p className="codex-quota-detail">Account changes are available when agent work finishes.</p> : null}
              </>
            ) : (
              <>
                {remaining === 0 ? <p className="codex-quota-detail tone-orange">Out of {name} usage for this window. Switch accounts or wait for the reset.</p> : null}
                <div className="codex-quota-actions">
                  <Button variant="outline" size="sm" disabled={accountDisabled} onClick={() => onAccountAction('switchAccount')}>Switch account…</Button>
                  <Button variant="ghost" size="sm" disabled={accountDisabled} onClick={() => onAccountAction('signOut')}>Sign out</Button>
                </div>
                {!canManageAccount && !blocked ? <p className="codex-quota-detail">Account changes are available when agent work finishes.</p> : null}
              </>
            )}
          </footer>
        ) : null}
      </PopoverContent>
    </Popover>
  );
}

const providerNames: Record<string, string> = {
  codex: 'Codex', claude: 'Claude Code', antigravity: 'Antigravity', kimi: 'Kimi Code', opencode: 'OpenCode', qwen: 'Qwen Code',
};

export function quotaProvider(model: string): string | undefined {
  if (isCodexCLIModel(model)) return 'codex';
  const match = /^cli\/(claude|antigravity|kimi|opencode|qwen)\/(?:default|model\/(.+))$/u.exec(model);
  if (!match || /[\u0000-\u001f\u007f]/u.test(model)) return;
  return match[1];
}

// Codex may return other products' buckets alongside the default Codex allowance.
export function codexModelBuckets(model: string, buckets?: CodexCLIUsageBucket[]) {
  if (!buckets) return;
  const slug = model.slice('cli/codex/model/'.length);
  const dedicated = buckets.find(bucket => bucket.id === slug);
  return dedicated ? [dedicated] : buckets.filter(bucket => bucket.id === 'codex');
}

type Selection = {taskID?: string};

export function SelectedCLIUsage({
  model, selection, blocked, busy = false, setup, canManageAccount = false, onAccountAction,
}: {
  model: string; selection: Selection; blocked: boolean; busy?: boolean;
  setup?: ModelProviderSetup; canManageAccount?: boolean; onAccountAction?: (operation: CodexAccountAction) => void;
}) {
  const provider = quotaProvider(model);
  if (!provider) return null;
  const name = providerNames[provider];
  if (provider === 'qwen') return <CodexCLIUsage name={name} buckets={[]} supported={false} refreshing={false}
    blocked={blocked} onRefresh={() => {}} unavailable="Qwen Code reports token usage without a remaining plan percentage." />;
  const codexSetup = provider === 'codex' ? setup : undefined;
  return <LiveUsage key={JSON.stringify([model, selection.taskID, codexSetup?.connected ?? null, codexSetup?.checkStatus ?? null])}
    model={model} selection={selection} name={name} blocked={blocked} busy={busy}
    setup={codexSetup} canManageAccount={canManageAccount} onAccountAction={provider === 'codex' ? onAccountAction : undefined} />;
}

function LiveUsage({model, selection, name, blocked, busy, setup, canManageAccount, onAccountAction}: {
  model: string; selection: Selection; name: string; blocked: boolean; busy: boolean;
  setup?: ModelProviderSetup; canManageAccount?: boolean; onAccountAction?: (operation: CodexAccountAction) => void;
}) {
  const [buckets, setBuckets] = useState<CodexCLIUsageBucket[] | undefined>(undefined);
  const [reading, setReading] = useState(false);
  const alive = useRef(true);
  const pending = useRef(false);
  const lastRead = useRef(0);
  const wasBusy = useRef(busy);
  const quotaPaused = setup?.checkStatus === 'signInRequired' || setup?.checkStatus === 'installRequired' || setup?.checkStatus === 'settingUp';
  async function refresh(force = false) {
    if (blocked || quotaPaused || pending.current || (!force && Date.now() - lastRead.current < 15000)) return;
    const bridge = window.webkit?.messageHandlers?.agentCLIUsage;
    if (!bridge) return;
    pending.current = true;
    lastRead.current = Date.now();
    setReading(true);
    try {
      const result = await bridge.postMessage({action: 'readCLIUsage', model, ...selection});
      if (alive.current) setBuckets(Array.isArray(result) ? isCodexCLIModel(model) ? codexModelBuckets(model, result) : result : undefined);
    } catch { if (alive.current) setBuckets(undefined); }
    finally { pending.current = false; if (alive.current) setReading(false); }
  }
  useEffect(() => {
    alive.current = true;
    function onFocus() { if (document.visibilityState === 'visible') void refresh(); }
    window.addEventListener('focus', onFocus);
    document.addEventListener('visibilitychange', onFocus);

    return () => {
      alive.current = false;
      window.removeEventListener('focus', onFocus);
      document.removeEventListener('visibilitychange', onFocus);

    };
  }, [blocked]);
  useEffect(() => {
    if (!buckets?.length) return;
    const expiry = setTimeout(() => setBuckets(undefined), 300000);
    return () => clearTimeout(expiry);
  }, [buckets]);
  useEffect(() => {
    if (!busy && wasBusy.current) void refresh(true);
    wasBusy.current = busy;
  }, [busy, blocked]);
  return <CodexCLIUsage name={name} buckets={buckets} refreshing={reading} blocked={blocked}
    setup={setup} canManageAccount={canManageAccount} onAccountAction={onAccountAction}
    onInspect={() => { void refresh(); }} onManualRefresh={() => { void refresh(true); }}
    unavailable={`${name} did not report a quota window for this model and account.`} onRefresh={() => { void refresh(); }} />;
}
