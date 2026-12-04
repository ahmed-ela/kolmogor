import { useEffect, useState } from 'octane';
import {
  DropdownMenu, DropdownMenuContent, DropdownMenuItem, DropdownMenuPortal,
  DropdownMenuRadioGroup, DropdownMenuRadioItem, DropdownMenuSub,
  DropdownMenuSubContent, DropdownMenuSubTrigger, DropdownMenuTrigger,
} from '@octanejs/shadcn/DropdownMenu';
import { Button } from '@octanejs/shadcn/Button';
import { Icon } from './Icon';
import { ModelProviderIcon } from './ModelProviderIcon';
import type { ModelOption, ModelProviderSetup, NativeAction, WebsiteModelProvider } from './types';

function fullModelLabel(option: ModelOption): string {
  return option.label.split(' · ')[0];
}

export function modelOptionLabel(option: ModelOption): string {
  const label = fullModelLabel(option);
  const separator = label.indexOf(' / ');
  return separator < 0 ? label : label.slice(separator + 3);
}

function isCustomAPIWithPausedProviderID(option?: ModelOption): boolean {
  return option !== undefined && option.available !== false && option.selectable !== false
    && (option.id.startsWith('api/cerebras/model/') || option.id.startsWith('api/groq/model/'));
}

export function ModelLabel({ model, option, group }: { model: string; option?: ModelOption; group?: ModelProviderGroup }) {
  const fullLabel = option ? fullModelLabel(option) : model;
  const separator = fullLabel.indexOf(' / ');
  return <span className="model-option-label" title={fullLabel}>
    {(group?.genericAPIIcon ?? isCustomAPIWithPausedProviderID(option))
      ? <Icon name="sparkles" size={16} /> : <ModelProviderIcon model={group?.iconModel ?? model} />}
    {separator >= 0 && <span className="sr-only">{fullLabel.slice(0, separator)}: </span>}
    <span className="model-option-name">{option ? modelOptionLabel(option) : model}</span>
  </span>;
}

const websiteProviderNames: Record<WebsiteModelProvider, string> = {
  chatgpt: 'ChatGPT', gemini: 'Gemini', claude: 'Claude', groq: 'Groq', grok: 'Grok',
  kimi: 'Kimi', qwen: 'Qwen', deepseek: 'DeepSeek',
};
const websiteDefaultModels = new Set(Object.keys(websiteProviderNames).map((provider) => `browser/${provider}`));
// Account catalogs and provider-specific model filters are owned by native discovery.
function isVisibleModel(model: string): boolean {
  return (model.startsWith('browser/') || model.startsWith('api/') || model.startsWith('cli/')) && !websiteDefaultModels.has(model);
}

const providerNames: Record<string, string> = {
  ...websiteProviderNames,
  cerebras: 'Cerebras', alibaba: 'Alibaba', openai: 'OpenAI',
};

type ModelProviderGroup = { route: string; id: string; name: string; iconModel: string; genericAPIIcon: boolean; setup?: ModelProviderSetup; options: ModelOption[] };

export function groupModelOptions(options: ModelOption[], model: string, setups: ModelProviderSetup[] = []): ModelProviderGroup[] {
  const visibleOptions = options.filter((option) => option.selectable !== false && isVisibleModel(option.id));
  // Preserve an unavailable saved selection without substituting another model.
  if (model.startsWith('browser/') && isVisibleModel(model) && !options.some((option) => option.id === model)) {
    visibleOptions.push({ id: model, label: model, detail: model, highMemory: false, available: false });
  }
  const groups = new Map<string, ModelProviderGroup>();
  for (const setup of setups) {
    const [transport, provider] = setup.route.split('/');
    groups.set(setup.route, { route: setup.route, id: provider, name: setup.name, setup, options: [],
      iconModel: transport === 'api' ? 'api/alibaba' : setup.route, genericAPIIcon: false });
  }
  for (const option of visibleOptions) {
    const [transport, provider] = option.id.split('/');
    const route = transport + '/' + provider;
    let group = groups.get(route);
    if (!group) {
      const label = fullModelLabel(option);
      const separator = label.indexOf(' / ');
      const configuredName = separator > 0 ? label.slice(0, separator) : provider;
      const genericAPIIcon = isCustomAPIWithPausedProviderID(option)
        || (transport === 'api' && (Object.hasOwn(websiteProviderNames, provider) || (provider === 'alibaba' && setups.length > 0)));
      const groupID = genericAPIIcon ? route : provider;
      const name = transport !== 'cli' && !genericAPIIcon && Object.hasOwn(providerNames, provider) ? providerNames[provider] : configuredName;
      group = { route, id: groupID, name, iconModel: option.id, genericAPIIcon, options: [] };
      groups.set(route, group);
    }
    group.options.push(option);
  }
  return [...groups.values()];
}

function effortLabel(value: string): string {
  if (value === 'xhigh') return 'Extra high';
  return value.split(/[_-]/).filter(Boolean).map((part) => part.charAt(0).toUpperCase() + part.slice(1)).join(' ');
}

function ThinkingEffortSubmenu({ option, selected, effort, disabled, onSelect }: {
  option: ModelOption; selected: boolean; effort?: string; disabled: boolean; onSelect: (model: string, effort?: string) => void;
}) {
  const name = modelOptionLabel(option);
  return <DropdownMenuSub>
    <DropdownMenuSubTrigger textValue={name} title={option.detail} disabled={disabled} className="model-provider-option">
      <span className="model-provider-name">{name}</span>
      {selected && <Icon name="check" size={12} />}
    </DropdownMenuSubTrigger>
    <DropdownMenuPortal>
      <DropdownMenuSubContent className="model-selector-submenu" sideOffset={6} collisionPadding={12} aria-label={name + ' thinking effort'}>
        <div className="model-setup-detail">Thinking effort</div>
        <DropdownMenuRadioGroup value={selected ? effort ?? '' : undefined} onValueChange={(value: string) => onSelect(option.id, value || undefined)}>
          <DropdownMenuRadioItem value="" disabled={disabled}>
            {option.defaultThinkingEffort ? 'Default (' + effortLabel(option.defaultThinkingEffort) + ')' : 'Provider default'}
          </DropdownMenuRadioItem>
          {option.thinkingEfforts?.map(value => <DropdownMenuRadioItem key={value} value={value} textValue={effortLabel(value)} disabled={disabled}>
            {effortLabel(value)}
          </DropdownMenuRadioItem>)}
        </DropdownMenuRadioGroup>
      </DropdownMenuSubContent>
    </DropdownMenuPortal>
  </DropdownMenuSub>;
}

type CLISetupOperation = Extract<NativeAction, { action: 'manageCLISetup' }>['operation'];
export function ModelSelector({ options, model, thinkingEffort, label, disabled = false, className, boundToRuntime = false,
  setups = [], canConnect = false, canDiscoverCLI = false, onConnect, onCLISetup, onRefresh, onSelect }: { boundToRuntime?: boolean; options: ModelOption[]; setups?: ModelProviderSetup[]; canDiscoverCLI?: boolean;
  onRefresh?: (action: WebsiteModelsRefreshAction) => void; canConnect?: boolean; onConnect?: (route: string) => void; onCLISetup?: (route: string, operation: CLISetupOperation) => void; model: string; label: string; disabled?: boolean;
  thinkingEffort?: string; className?: string; onSelect: (model: string, effort?: string) => void }) {
  const selected = options.find((option) => option.id === model);
  const displayedEffort = thinkingEffort ?? selected?.defaultThinkingEffort;
  const effortText = thinkingEffort && selected && !selected.thinkingEfforts?.includes(thinkingEffort)
    ? (selected.thinkingEfforts?.length ? 'Choose effort' : 'Reselect model')
    : displayedEffort && effortLabel(displayedEffort);
  const groups = groupModelOptions(options, model, setups);
  const unavailable = setups.length > 0 && (!selected || selected.available === false || selected.selectable === false);
  const needsSelection = unavailable && !(boundToRuntime && model);
  const setupLabel = groups.some(group => group.options.some(option => option.available !== false)) ? 'Choose model' : 'Connect a provider';
  const [open, setOpen] = useState(false);
  useEffect(() => { if (disabled) setOpen(false); }, [disabled]);
  const selectModel = (value: string, effort?: string) => {
    const option = groups.flatMap((group) => group.options).find((entry) => entry.id === value);
    if (disabled || !option || option.available === false || (effort !== undefined && !option.thinkingEfforts?.includes(effort))) return;
    if (effort === undefined) onSelect(value);
    else onSelect(value, effort);
    setOpen(false);
  };
  return (
    <DropdownMenu open={open && !disabled} onOpenChange={(next: boolean) => setOpen(next && !disabled)}>
      <DropdownMenuTrigger asChild disabled={disabled}>
        <Button type="button" variant="outline" size="sm" disabled={disabled}
          className={`model-selector-trigger ${className ?? ''}`}
          aria-label={`${label}: ${needsSelection ? setupLabel : selected ? fullModelLabel(selected) : model}${!needsSelection && effortText ? ", " + effortText + " thinking effort" : ""}`} title={selected?.detail ?? model}>
          {needsSelection ? <span>{setupLabel}</span> : <ModelLabel model={model} option={selected} group={groups.find((group) => group.options.some((option) => option.id === model))} />}
          {!needsSelection && effortText && <span className="model-effort-value">{effortText}</span>}
          {unavailable && !needsSelection && <span className="model-effort-value">Unavailable</span>}
          <span className="model-selector-chevron"><Icon name="chevron" size={12} /></span>
        </Button>
      </DropdownMenuTrigger>
      <DropdownMenuContent className="model-selector-content" align="start" collisionPadding={12} aria-label="Model providers">
        {groups.map((group) => <DropdownMenuSub key={group.route} onOpenChange={(opened: boolean) => {
          if (opened && group.route.startsWith('cli/') && group.setup && !group.setup.connected
              && group.setup.checkStatus !== 'checking' && group.setup.checkStatus !== 'settingUp' && canDiscoverCLI) onConnect?.(group.route);
        }}>
          <DropdownMenuSubTrigger disabled={disabled} textValue={group.name} className="model-provider-option"
            data-provider={group.id}>
            {group.genericAPIIcon ? <Icon name="sparkles" size={16} /> : <ModelProviderIcon model={group.iconModel} />}
            <span className="model-provider-name">{group.name}</span>
          </DropdownMenuSubTrigger>
          <DropdownMenuPortal>
            <DropdownMenuSubContent className="model-selector-submenu" sideOffset={6} collisionPadding={12}
              aria-label={`${group.name} ${group.id === 'deepseek' ? 'modes' : 'models'}`}>
              <DropdownMenuRadioGroup value={model} onValueChange={selectModel}>
                {group.options.filter((option) => !group.setup || option.available !== false).map((option) => option.thinkingEfforts?.length ? (
                  <ThinkingEffortSubmenu key={option.id} option={option} selected={model === option.id}
                    effort={thinkingEffort} disabled={disabled || option.available === false} onSelect={selectModel} />
                ) : <DropdownMenuRadioItem key={option.id} value={option.id}
                  textValue={modelOptionLabel(option)} title={option.detail} disabled={disabled || option.available === false}>
                  <span className="model-option-name">{modelOptionLabel(option)}</span>
                  {option.available === false && <span className="model-option-unavailable"> (unavailable)</span>}
                </DropdownMenuRadioItem>)}
              </DropdownMenuRadioGroup>
              {group.setup && <ProviderSetupActions setup={group.setup}
                cliDiscoveryDisabled={disabled || !canDiscoverCLI}
                hasModels={group.options.some((option) => option.available !== false)} disabled={disabled || !canConnect}
                onCLISetup={(operation) => onCLISetup?.(group.route, operation)} onConnect={() => { if (!group.route.startsWith('cli/')) setOpen(false); onConnect?.(group.route); }} onRefresh={onRefresh} />}
            </DropdownMenuSubContent>
          </DropdownMenuPortal>
        </DropdownMenuSub>)}
        {groups.length === 0 && <DropdownMenuItem disabled>No models available</DropdownMenuItem>}
      </DropdownMenuContent>
    </DropdownMenu>
  );
}

function ProviderSetupActions({ setup, hasModels, disabled, cliDiscoveryDisabled, onConnect, onCLISetup, onRefresh }: {
  cliDiscoveryDisabled: boolean;
  setup: ModelProviderSetup; hasModels: boolean; disabled: boolean; onConnect: () => void; onCLISetup: (operation: CLISetupOperation) => void; onRefresh?: (action: WebsiteModelsRefreshAction) => void;
}) {
  if (setup.route.startsWith('cli/')) {
    if (setup.checkStatus === 'settingUp') return <>
      <div role="status" className="model-setup-detail">{setup.route === 'cli/codex'
        ? 'Finish signing in using Kolmogor’s browser. Models will refresh automatically.'
        : 'Setup is in progress. Kolmogor will check the connection automatically when it finishes.'}</div>
      <DropdownMenuItem onSelect={() => onCLISetup('stopWaiting')}>Stop waiting</DropdownMenuItem>
    </>;
    const isCodex = setup.route === 'cli/codex';
    const showCodexAccountActions = isCodex && (hasModels || setup.connected);
    const showCodexSignOutWhenUnavailable = isCodex && !showCodexAccountActions && setup.checkStatus === 'unavailable';
    const setupActionsBlocked = disabled && !cliDiscoveryDisabled && (
      ['installRequired', 'signInRequired', 'unavailable'].includes(setup.checkStatus ?? '') || showCodexAccountActions
    );
    return <>
    {setup.detail && <div role="status" className="model-setup-detail">{setup.detail}</div>}
    {setupActionsBlocked &&
      <div className="model-setup-detail">You can check models now. CLI setup is available when other agent work finishes.</div>}
    {setup.checkStatus === 'installRequired' && <DropdownMenuItem disabled={disabled} onSelect={() => onCLISetup('install')}>
      Install {setup.name}…
    </DropdownMenuItem>}
    {(setup.checkStatus === 'signInRequired' || setup.checkStatus === 'unavailable') && <DropdownMenuItem disabled={disabled}
      onSelect={() => onCLISetup('signIn')}>Sign in with {setup.name}…</DropdownMenuItem>}
    {showCodexAccountActions && <DropdownMenuItem disabled={disabled || setup.checkStatus === 'checking'}
      onSelect={() => onCLISetup('switchAccount')}>Switch account…</DropdownMenuItem>}
    {(showCodexAccountActions || showCodexSignOutWhenUnavailable) && <DropdownMenuItem disabled={disabled || setup.checkStatus === 'checking'}
      onSelect={() => onCLISetup('signOut')}>Sign out</DropdownMenuItem>}
    <DropdownMenuItem disabled={cliDiscoveryDisabled || setup.checkStatus === 'checking'} onSelect={(event: Event) => {
      event.preventDefault();
      onConnect();
    }}>{setup.checkStatus === 'checking' ? 'Checking available models…' : hasModels ? 'Refresh models' : 'Check available models'}</DropdownMenuItem>
  </>;
  }
  if (hasModels) {
    return setup.route === 'browser/kimi'
      ? <DropdownMenuItem disabled={disabled} onSelect={onConnect}>Manage Kimi sign-in</DropdownMenuItem> : null;
  }
  const refresh = websiteModelsRefreshAction(setup.route);
  if (!refresh) return <DropdownMenuItem disabled={disabled} onSelect={onConnect}>
    {setup.connected ? 'Manage API connection' : 'Connect API'}
  </DropdownMenuItem>;
  const status = setup.checkStatus;
  return <>
    {(status !== 'checking') && <DropdownMenuItem disabled={disabled} onSelect={onConnect}>
      {status === 'unavailable' ? 'Open ' + setup.name : 'Sign in to ' + setup.name}
    </DropdownMenuItem>}
    <DropdownMenuItem disabled={disabled || !onRefresh || status === 'checking'} onSelect={(event: Event) => {
      event.preventDefault();
      if (!disabled && status !== 'checking') onRefresh?.(refresh);
    }}>
      {status === 'checking' ? 'Checking available models…' : status ? 'Check again' : 'Check available models'}
    </DropdownMenuItem>
  </>;
}

type WebsiteModelsRefreshAction = Extract<NativeAction, { action: 'refreshWebsiteModels' }>;

export function websiteModelsRefreshAction(model?: string): WebsiteModelsRefreshAction | undefined {
  if (model === undefined) return { action: 'refreshWebsiteModels' };
  if (model === 'browser/deepseek/mode/chat' || model === 'browser/deepseek/mode/deepthink')
    return { action: 'refreshWebsiteModels', provider: 'deepseek' };
  const match = /^browser\/([a-z][a-z0-9_-]*)(?:\/choice\/[A-Za-z0-9_-]+)?$/.exec(model);
  return match && match[0] === model && Object.hasOwn(websiteProviderNames, match[1])
    ? { action: 'refreshWebsiteModels', provider: match[1] as WebsiteModelProvider } : undefined;
}

export function WebsiteModelsRefresh({ model, refreshing = false, canRefresh = false, onRefresh }: {
  model?: string; refreshing?: boolean; canRefresh?: boolean; onRefresh: (action: WebsiteModelsRefreshAction) => void }) {
  const action = websiteModelsRefreshAction(model);
  if (!action) return null;
  const provider = action.provider && websiteProviderNames[action.provider];
  const label = provider ? `Refresh ${provider} models` : 'Refresh models';
  return <Button variant="ghost" size="sm" aria-label={provider ? label : 'Refresh website models'}
    title={canRefresh ? `Read the model choices available in your signed-in ${provider ? `${provider} website` : 'websites'}`
      : 'Finish active tasks and approvals before refreshing website models'}
    disabled={refreshing || !canRefresh} onClick={() => onRefresh(action)}>{refreshing ? 'Refreshing…' : label}</Button>;
}
