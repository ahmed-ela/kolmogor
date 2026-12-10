import { Button } from '@octanejs/shadcn/Button';
import type { AppSnapshot, NativeAction } from './types';

export function MacProviderAccounts({ snapshot, post }: { snapshot: AppSnapshot; post: (action: NativeAction) => void }) {
  const reasons = { checking: 'Checking…', installRequired: 'Not installed', signInRequired: 'Sign-in required',
    settingUp: 'Setup in progress', unavailable: 'Unavailable' };
  const row = (setup: AppSnapshot['providerSetups'][number]) => {
    const cli = setup.route.startsWith('cli/');
    const status = setup.checkStatus ? reasons[setup.checkStatus] : setup.connected ? 'Models available' : 'Not checked';
    const operation = cli && (setup.checkStatus === 'installRequired' ? 'install' : setup.checkStatus === 'signInRequired' ? 'signIn' : undefined);
    return <div className="setting-row" key={setup.route}>
      <span><strong>{setup.name}</strong><small>{status}</small></span>
      <Button variant="outline" aria-label={`${operation === 'install' ? 'Install' : operation === 'signIn' ? 'Sign in to' : cli ? 'Check models for' : 'Open'} ${setup.name}`}
        disabled={setup.checkStatus === 'checking' || setup.checkStatus === 'settingUp' ||
          !(cli && !operation ? snapshot.canDiscoverCLIModels : snapshot.canRefreshWebsiteModels)}
        onClick={() => operation ? post({action:'manageCLISetup', route:setup.route, operation})
          : post({action:'connectModelProvider', route:setup.route})}>
        {operation === 'install' ? 'Install…' : operation === 'signIn' ? 'Sign in…' : cli ? 'Check models' : 'Open site'}
      </Button>
    </div>;
  };
  return <section>
    <h2>AI providers on this Mac</h2>
    <p className="model-note">These connections are separate from your hosted workspace accounts.</p>
    {(['cli/', 'browser/'] as const).map(prefix => {
      const providers = snapshot.providerSetups.filter(p => p.route.startsWith(prefix));
      const visible = providers.filter(p => p.connected || (p.checkStatus && p.checkStatus !== 'installRequired'));
      const other = providers.filter(p => !visible.includes(p));
      return <div key={prefix} className="settings-provider-group">
        <h3>{prefix === 'cli/' ? 'Local CLIs' : 'Provider websites'}</h3>
        {visible.map(row)}
        {!!other.length && <details><summary>{visible.length ? 'Other providers' : 'Show providers'} ({other.length})</summary>{other.map(row)}</details>}
      </div>;
    })}
    <div className="setting-row"><span><strong>API providers</strong><small>
      {snapshot.configuredAPIProviderNames?.join(' · ') || 'No API providers configured'}
    </small></span><Button variant="outline" onClick={() => post({ action: 'showAPIProviders' })}>Manage API providers</Button></div>
  </section>;
}
