import { describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { firstMarker, markerLine, installObservedModelPicker } from './embedded-provider-adapter-fixture';

export function defineWebsiteModelChoiceTests(provider: 'chatgpt' | 'gemini' | 'claude', make: (owned?: boolean) => any, Node: any) {
  const target = provider === 'chatgpt' ? 'High' : provider === 'gemini' ? '3.8 Flash' : 'Sonnet 4.6';
  const initial = provider === 'chatgpt' ? 'Medium' : provider === 'gemini' ? '3.1 Pro' : 'Sonnet 5.5';
  const choice = (label: string) => provider === 'chatgpt' && ['Instant', 'Medium', 'High', 'Extra High', 'Pro', 'GPT-6 Pro'].includes(label)
    ? { key: 'chat/latest/' + (label === 'GPT-6 Pro' ? 'pro' : label.toLowerCase().replace(' ', '-')), label }
    : { key: label, label };
  const selectionSource = provider === 'chatgpt' ? 'selected_model_indicator' : 'checked_model_option';
  // Model-only ChatGPT and Gemini reads prove selection once in the final guard.
  const modelOnlyOpens = provider === 'claude' ? 2 : 1;
  const proofOpenings = (action: string) => action === 'verifyModel' && modelOnlyOpens === 1 ? [1] : [1, 2];
  const setup = (owned = false, behavior: { genericHeader?: boolean; closedGenericHeader?: boolean; closedCompositeHeader?: boolean; versionedHeader?: boolean; resetToPowerOnClose?: boolean; unmountMenus?: boolean; replacePrimaryOnSecondary?: boolean;
    geminiMenuitemMarkers?: boolean; escapeOnlyClose?: boolean; inlineFamilyPanel?: boolean; parentReturnAfterSelection?: boolean } = {}) => {
    const f = make(owned);
    if (provider === 'chatgpt') f.composer.focus = () => { f.document.activeElement = f.composer; };
    return { f, picker: installObservedModelPicker(f, provider, Node, behavior) };
  };
  const advance = async (f: any, action: string, overrides: Record<string, unknown> = {}) => {
    let result: any;
    for (let step = 0; step < 6; step++) {
      result = await f.run(action, overrides);
      if (!result.pending) return result;
    }
    return result;
  };
  const replaceFirstRoot = (f: any, originalRoot: any, originalBody: any) => {
    let replacementBody: any;
    const clone = (node: any): any => {
      const copy = new Node(node.tagName, { ...node.values }, node.text);
      if (node === originalBody) replacementBody = copy;
      copy.append(...node.children.map(clone)); return copy;
    };
    const root = clone(originalRoot), parent = originalRoot.parentElement;
    parent.children[parent.children.indexOf(originalRoot)] = root; root.parentElement = parent;
    originalRoot.connected = false; originalRoot.parentElement = null;
    return { root, body: replacementBody, parent };
  };
  const firstRoot = (f: any) => provider === 'chatgpt' ? f.userBody.parentElement : f.userRoot;
  describe(`${provider} exact website model choices`, () => {
    test('standalone adapter embeds the audited shared model-control source exactly', () => {
      const helper = readFileSync(new URL('./embedded-model-choice-helper.js', import.meta.url), 'utf8');
      const source = readFileSync(new URL(`../Sources/Computa/Resources/BrowserModels/${provider}.js`, import.meta.url), 'utf8');
      expect(source.startsWith(helper + '\n')).toBe(true);
    });

    test('diagnostic phases are finite, opt in to one operation and contain no page content', async () => {
      const { f } = setup();
      const posted: any[] = [];
      f.window.webkit.messageHandlers.computaModelDiagnostic = { postMessage: (body: any) => posted.push(body) };
      await f.run('inspect');
      expect(posted).toEqual([]);
      const operationID = 'a909845c-2857-4b22-a66b-261b22281513';
      await f.run('inspect', { operationID });
      expect(posted.length).toBeGreaterThan(0);
      const swift = readFileSync(new URL('../Sources/Computa/Browser/EmbeddedBrowserSession.swift', import.meta.url), 'utf8');
      const enumBody = swift.split('enum ModelAdapterPhase: String, CaseIterable {')[1].split('\n    }')[0];
      const phases = [...enumBody.matchAll(/case \w+ = "([a-z_]+)"/g)].map(match => match[1]);
      for (const body of posted) {
        expect(Object.keys(body).sort()).toEqual(['operationID', 'ownerToken', 'phase']);
        expect(body.operationID).toBe(operationID);
        expect(body.ownerToken).toMatch(/^[a-f0-9-]{36}$/i);
        expect(phases).toContain(body.phase);
      }
    });

    test('a missing or throwing diagnostic sink cannot change the adapter result', async () => {
      const baseline = setup().f;
      const expected = await baseline.run('inspect');
      const missing = setup().f;
      const throwing = setup().f;
      throwing.window.webkit.messageHandlers.computaModelDiagnostic = { postMessage: () => { throw new Error('PRIVATE_RAW_PAGE_CANARY'); } };
      const request = { operationID: 'a909845c-2857-4b22-a66b-261b22281513' };
      expect(await missing.run('inspect', request)).toEqual(expected);
      expect(await throwing.run('inspect', request)).toEqual(expected);
    });

    test('native clock expires a wait when website timers never run and supplies no positive proof', async () => {
      const helper = readFileSync(new URL('./embedded-model-choice-helper.js', import.meta.url), 'utf8');
      const AsyncFunction = Object.getPrototypeOf(async function() {}).constructor;
      const execute = new AsyncFunction('input', 'window', 'document', 'MutationObserver', 'setTimeout', 'globalThis',
        helper + '\nreturn await websiteModelWaitForChange(Date.now() + 25, () => false);');
      const input = { ownerToken: 'f33c8869-a5d3-4b9d-b29e-7b6f591a8e30', operationID: 'a909845c-2857-4b22-a66b-261b22281513' };
      const posted: any[] = []; let pageTimers = 0, disconnected = 0;
      const window: any = { webkit: { messageHandlers: { computaModelClock: { postMessage: (body: any) => {
        posted.push(body); return new Promise(resolve => setTimeout(() => resolve(true), 25));
      } } } } }; window.top = window;
      class Observer { constructor(_callback: any) {} observe() {} disconnect() { disconnected++; } }
      const pending = execute(input, window, { documentElement: {} }, Observer, () => { pageTimers++; }, {});
      const result = await Promise.race([pending, new Promise((_, reject) => setTimeout(() => reject(new Error('native clock control deadline')), 200))]);
      expect(result).toBe(false);
      expect(pageTimers).toBe(0);
      expect(disconnected).toBe(1);
      expect(posted).toHaveLength(1);
      expect(Object.keys(posted[0]).sort()).toEqual(['milliseconds', 'operationID', 'ownerToken']);
      expect(posted[0]).toMatchObject(input);
      expect(posted[0].milliseconds).toBeGreaterThan(0);
      expect(posted[0].milliseconds).toBeLessThanOrEqual(25);
    });

    test('a real DOM condition wins once over a later native expiry and rejected clocks fail closed', async () => {
      const helper = readFileSync(new URL('./embedded-model-choice-helper.js', import.meta.url), 'utf8');
      const AsyncFunction = Object.getPrototypeOf(async function() {}).constructor;
      const execute = new AsyncFunction('input', 'window', 'document', 'MutationObserver', 'setTimeout', 'globalThis', 'condition',
        helper + '\nreturn await websiteModelWaitForChange(Date.now() + 100, condition);');
      const input = { ownerToken: 'f33c8869-a5d3-4b9d-b29e-7b6f591a8e30', operationID: 'a909845c-2857-4b22-a66b-261b22281513' };
      let wake: (() => void) | undefined, expire: ((value: any) => void) | undefined, condition = false, disconnects = 0;
      const window: any = { webkit: { messageHandlers: { computaModelClock: { postMessage: () => new Promise(resolve => { expire = resolve; }) } } } }; window.top = window;
      class Observer { constructor(callback: any) { wake = callback; } observe() {} disconnect() { disconnects++; } }
      const pending = execute(input, window, { documentElement: {} }, Observer, () => { throw new Error('page timer must not run'); }, {}, () => condition);
      condition = true; wake!();
      expect(await pending).toBe(true);
      expire!(true); await Promise.resolve(); await Promise.resolve();
      expect(disconnects).toBe(1);
      window.webkit.messageHandlers.computaModelClock.postMessage = () => Promise.reject(new Error('clock rejected'));
      expect(await execute(input, window, { documentElement: {} }, Observer, () => { throw new Error('page timer must not run'); }, {}, () => false)).toBe(false);
    });

    test('discovery exposes enabled family leaves and excludes descriptions, effort and upgrades', async () => {
      const { f, picker } = setup();
      const result = await advance(f, 'discoverModels');
      const expected = provider === 'chatgpt' ? ['Instant', 'Medium', 'High', 'Extra High', 'GPT-6 Pro']
        : provider === 'gemini' ? ['3.5 Flash-Lite', '3.8 Flash', '3.1 Pro']
          : ['Sonnet 5.5', 'Haiku 4.5', 'Sonnet 5', 'Sonnet 4.6'];
      expect(result.modelChoices).toEqual(expected.map(choice));
      expect(result.modelChoices.some((item: any) => /thinking|Upgrade|Leaving|answers|reasoning|help/.test(item.label))).toBe(false);
      expect(picker.options.reduce((sum: number, option: any) => sum + option.clicks, 0)).toBe(0);
      expect(picker.trigger.clicks).toBeLessThanOrEqual(provider === 'chatgpt' ? 3 : 2);
      if (picker.secondary) expect(picker.secondary.clicks).toBe(1);
      expect((await f.run('discoverModels')).modelChoices).toEqual(result.modelChoices);
      expect(picker.trigger.clicks).toBeLessThanOrEqual(provider === 'chatgpt' ? 3 : 2);
    });

    if (provider === 'claude') test('discovery closes a nested-only Escape before separately dismissing its owned parent', async () => {
      const { f, picker } = setup();
      picker.nested.onDispatch = (event: any) => {
        if (event.type === 'keydown' && event.key === 'Escape') picker.nested.values.hidden = '';
      };
      expect((await f.run('discoverModels')).pending).toBe(true);
      expect((await f.run('discoverModels')).pending).toBe(true);
      const pending = f.run('discoverModels');
      for (let phase = 0; phase < 4; phase++) {
        for (let tick = 0; tick < 40; tick++) await Promise.resolve();
        f.flush();
      }
      const result = await pending;
      expect(result.error).toBeUndefined();
      expect(result.modelChoices).toEqual(['Sonnet 5.5', 'Haiku 4.5', 'Sonnet 5', 'Sonnet 4.6'].map(choice));
      expect(picker.nested.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
      expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
      expect(picker.trigger.clicks).toBe(1);
      expect(picker.secondary.clicks).toBe(1);
      expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      expect(f.send.clicks).toBe(0);
      expect((await f.run('discoverModels')).modelChoices).toEqual(result.modelChoices);
      expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
    });

    if (provider === 'claude') test('discovery never retries an uncertain popup dismissal or dismisses a changed parent', async () => {
      for (const failure of ['ignored_child', 'ignored_parent', 'lost_ack', 'owner', 'url', 'model', 'user', 'parent', 'foreign_menu', 'foreign_dialog']) {
        const { f, picker } = setup();
        const originalURL = f.document.URL, originalOwner = f.world.__computaModelOwner;
        if (failure === 'ignored_parent') picker.menu.onDispatch = () => {};
        picker.nested.onDispatch = (event: any) => {
          if (event.type !== 'keydown' || event.key !== 'Escape') return;
          if (failure === 'ignored_child') return;
          picker.nested.values.hidden = '';
          if (failure === 'lost_ack') throw new Error('PRIVATE ignored acknowledgement');
          if (failure === 'owner') f.world.__computaModelOwner = 'foreign-owner';
          if (failure === 'url') f.document.URL += '&foreign=1';
          if (failure === 'model') picker.selected('Haiku 4.5');
          if (failure === 'user') f.appendUser('A different user action');
          if (failure === 'parent') {
            picker.menu.connected = false;
            f.body.append(new Node('DIV', { role: 'menu', id: 'model-picker-menu', 'aria-labelledby': 'model-picker-button' }));
          }
          if (failure === 'foreign_menu') f.body.append(new Node('DIV', { role: 'menu', id: 'unrelated' }));
          if (failure === 'foreign_dialog') f.body.append(new Node('DIV', { role: 'dialog' }));
        };
        expect((await f.run('discoverModels')).pending).toBe(true);
        expect((await f.run('discoverModels')).pending).toBe(true);
        const pending = f.run('discoverModels');
        for (let phase = 0; phase < 4; phase++) {
          for (let tick = 0; tick < 40; tick++) await Promise.resolve();
          f.flush();
        }
        expect((await pending).error).toBeTruthy();
        const parentDismissals = failure === 'ignored_parent' ? 1 : 0;
        expect(picker.nested.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
        expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(parentDismissals);
        expect(picker.trigger.clicks).toBe(1);
        expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
        expect(f.send.clicks).toBe(0);
        // A later observation can never repeat either uncertain dismissal.
        f.document.URL = originalURL;
        if (failure === 'owner') f.world.__computaModelOwner = originalOwner;
        await f.run('discoverModels');
        expect(picker.nested.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
        expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(parentDismissals);
      }
    });

    if (provider === 'claude') test('discovery rejects a late parent closure even when its DOM signal wins the timer', async () => {
      const { f, picker } = setup();
      const now = Date.now;
      let elapsed = 0;
      Date.now = () => now() + elapsed;
      try {
        picker.nested.onDispatch = (event: any) => {
          if (event.key === 'Escape') picker.nested.values.hidden = '';
        };
        picker.menu.onDispatch = (event: any) => {
          if (event.key !== 'Escape') return;
          queueMicrotask(() => {
            elapsed = 1_801;
            picker.menu.values.hidden = ''; picker.trigger.values['aria-expanded'] = 'false';
            f.observers.at(-1).callback([]);
          });
        };
        await f.run('discoverModels'); await f.run('discoverModels');
        const result = await f.run('discoverModels');
        expect(result.error).toBe('model_unverified');
        expect(picker.nested.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
        expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
        await f.run('discoverModels');
        expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
        expect(f.send.clicks).toBe(0);
      } finally { Date.now = now; }
    });

    if (provider === 'claude') test('discovery latches an observed context violation even if restored before continuation', async () => {
      for (const changed of ['owner', 'url', 'model']) {
        const { f, picker } = setup();
        picker.nested.onDispatch = (event: any) => {
          if (event.key === 'Escape') picker.nested.values.hidden = '';
        };
        picker.menu.onDispatch = (event: any) => {
          if (event.key !== 'Escape') return;
          queueMicrotask(() => {
            const owner = f.world.__computaModelOwner, url = f.document.URL;
            if (changed === 'owner') f.world.__computaModelOwner = 'foreign-owner';
            if (changed === 'url') f.document.URL += '&changed=1';
            if (changed === 'model') picker.selected('Haiku 4.5');
            f.observers.at(-1).callback([]);
            f.world.__computaModelOwner = owner; f.document.URL = url; picker.selected('Sonnet 5.5');
            picker.menu.values.hidden = ''; picker.trigger.values['aria-expanded'] = 'false';
          });
        };
        await f.run('discoverModels'); await f.run('discoverModels');
        expect((await f.run('discoverModels')).error).toBe('model_unverified');
        expect(picker.nested.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
        expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
        await f.run('discoverModels');
        expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
        expect(f.send.clicks).toBe(0);
      }
    });

    if (provider === 'chatgpt') test('discovery and selection respect the range of the account Power control', async () => {
      const { f, picker } = setup();
      picker.slider.values['aria-valuemax'] = '2';
      const result = await advance(f, 'discoverModels');
      expect(result.modelChoices).toEqual(['Instant', 'Medium', 'High'].map(choice));
      const selecting = setup();
      selecting.picker.slider.values['aria-valuemax'] = '2';
      const attempt = await advance(selecting.f, 'selectModel', { modelChoice: choice('Pro') });
      expect(attempt.error).toBe('model_unavailable');
      expect(selecting.picker.powerItem.events.filter((event: any) => event.key?.startsWith('Arrow'))).toHaveLength(0);
    });

    if (provider === 'chatgpt') test('disabled pre-menu placeholder waits without claiming a model, then proves Extra High', async () => {
      for (const action of ['discoverModels', 'selectModel']) {
        const { f, picker } = setup();
        const { trigger } = picker, original = { ...trigger.values };
        trigger.values = { 'aria-label': 'Select ChatGPT model', disabled: '' };
        trigger.disabled = true;
        const input = action === 'selectModel' ? { modelChoice: choice('Extra High') } : {};
        for (let read = 0; read < 2; read++) {
          const pending = await f.run(action, input);
          expect(pending.pending).toBe(true);
          expect(pending.modelEvidence).toBeUndefined();
          expect(f.world.__computaModelSelection).toBeUndefined();
          expect(f.world.__computaModelDiscovery).toBeUndefined();
          expect(trigger.clicks).toBe(0);
          expect(f.composer.events).toHaveLength(0);
        }
        trigger.values = original;
        trigger.disabled = false;
        const result = await advance(f, action, input);
        expect(result.error).toBeUndefined();
        if (action === 'selectModel') expect(result.modelEvidence.selected).toEqual(choice('Extra High'));
        else expect(result.modelChoices).toContainEqual(choice('Extra High'));
      }
    });

    if (provider === 'chatgpt') test('pre-menu wait rejects a live, ambiguous or claimed control without input', async () => {
      for (const variant of ['enabled', 'duplicate', 'dialog', 'popup', 'controls', 'expanded', 'open', 'label', 'attempt', 'prior']) {
        const { f, picker } = setup();
        const { trigger } = picker;
        trigger.values = { 'aria-label': 'Select ChatGPT model' };
        trigger.disabled = variant !== 'enabled';
        if (variant === 'duplicate') f.body.append(new Node('BUTTON', { ...trigger.values }));
        if (variant === 'dialog') f.body.append(new Node('DIV', { role: 'dialog' }));
        if (variant === 'popup') trigger.values['aria-haspopup'] = 'listbox';
        if (variant === 'controls') trigger.values['aria-controls'] = 'foreign';
        if (variant === 'expanded') trigger.values['aria-expanded'] = 'true';
        if (variant === 'open') trigger.values['data-state'] = 'open';
        if (variant === 'label') trigger.values['aria-label'] += ' other';
        if (variant === 'attempt') f.world.__computaModelSelection = { started: true };
        if (variant === 'prior') f.world.__computaChatPresetPin = { owner: 'previous' };
        const result = await f.run('selectModel', { modelChoice: choice('Extra High') });
        expect(result.pending).not.toBe(true);
        expect(result.error).toBeTruthy();
        expect(trigger.clicks).toBe(0);
        expect(f.composer.events).toHaveLength(0);
      }
    });

    if (provider === 'chatgpt') test('discovery waits for a fresh disabled closed trigger without claiming or clicking it', async () => {
      const { f, picker } = setup();
      picker.trigger.values['aria-disabled'] = 'true';
      for (let read = 0; read < 3; read++) {
        expect((await f.run('discoverModels')).pending).toBe(true);
        expect(f.world.__computaModelDiscovery).toBeUndefined();
        expect(picker.trigger.clicks).toBe(0);
      }
      delete picker.trigger.values['aria-disabled'];
      const result = await advance(f, 'discoverModels');
      expect(result.error).toBeUndefined();
      expect(result.modelChoices).toEqual(['Instant', 'Medium', 'High', 'Extra High', 'GPT-6 Pro'].map(choice));
      expect(f.composer.textContent).toBe('');
      expect(f.composer.events).toHaveLength(0);
    });

    if (provider === 'chatgpt') test('disabled-trigger discovery waiting cannot hide ambiguity or relax selection', async () => {
      for (const failure of ['duplicate', 'menu', 'expanded', 'selection']) {
        const { f, picker } = setup();
        picker.trigger.values['aria-disabled'] = 'true';
        if (failure === 'duplicate') f.body.append(new Node('BUTTON', { 'aria-label': 'Select ChatGPT model', 'aria-disabled': 'true' }));
        if (failure === 'menu') f.body.append(new Node('DIV', { role: 'menu' }));
        if (failure === 'expanded') picker.trigger.values['aria-expanded'] = 'true';
        const pending = f.run(failure === 'selection' ? 'selectModel' : 'discoverModels', { modelChoice: choice('High') });
        for (let tick = 0; tick < 40; tick++) await Promise.resolve();
        f.advanceTime(1_801); f.flush();
        for (let tick = 0; tick < 40; tick++) await Promise.resolve();
        f.flush();
        const result = await pending;
        expect(result.pending).not.toBe(true);
        expect(result.error).toBeTruthy();
        expect(picker.trigger.clicks).toBe(0);
        expect(f.composer.textContent).toBe('');
        expect(f.composer.events).toHaveLength(0);
      }
    });

    if (provider === 'claude') {
      const choice = (label: string) => ({ key: label, label });
      const setup = () => {
        const f = make();
        const picker = installObservedModelPicker(f, 'claude', Node);
        const fable = picker.add(picker.menu, 'Fable 5.1', '');
        const opus = picker.add(picker.menu, 'Opus 5.5', '');
        const oldOpus = picker.add(picker.nested, 'Opus 4.6', '');
        return { f, picker, fable, opus, oldOpus };
      };
      const advance = async (f: any) => {
        for (let index = 0; index < 6; index++) {
          const result = await f.run('discoverModels');
          if (!result.pending) return result;
        }
        throw new Error('Synthetic discovery exceeded six reads');
      };
      const noActions = (x: ReturnType<typeof setup>) => {
        expect(x.picker.options.every((row: any) => row.clicks === 0)).toBe(true);
        expect(x.f.composer.textContent).toBe('');
        expect(x.f.send.clicks).toBe(0);
      };
      const distinctClose = (x: ReturnType<typeof setup>, afterChild: () => void = () => {}) => {
        const events: string[] = [], parentClose = x.picker.menu.onDispatch!;
        x.picker.nested!.onDispatch = (event: any) => {
          if (event.type !== 'keydown' || event.key !== 'Escape') return;
          events.push('child');
          x.picker.nested!.values.hidden = '';
          afterChild();
        };
        x.picker.menu.onDispatch = (event: any) => {
          if (event.type !== 'keydown' || event.key !== 'Escape') return;
          events.push('parent'); parentClose(event);
        };
        return events;
      };

      describe('Claude current discovery eligibility', () => {
        for (const drift of ['purchase_label', 'purchase_role', 'disabled', 'removed']) {
          test(`revalidation removes a primary choice that becomes ${drift} while More models opens`, async () => {
            const x = setup();
            const openNested = x.picker.secondary!.onClick!;
            x.picker.secondary!.onClick = () => {
              // This callback occurs after the primary choices were accumulated,
              // before the next ordinary discovery read sees both associated menus.
              openNested();
              if (drift === 'purchase_label' || drift === 'purchase_role')
                x.fable.append(new Node('P', {}, 'Buy credits'));
              if (drift === 'purchase_role') {
                x.fable.values.role = 'menuitem';
                delete x.fable.values['aria-checked'];
              }
              if (drift === 'disabled') x.fable.values['aria-disabled'] = 'true';
              if (drift === 'removed') x.fable.connected = false;
            };
            const result = await advance(x.f);
            expect(result.error).toBeUndefined();
            expect(result.modelChoices).toContainEqual(choice('Opus 5.5'));
            expect(result.modelChoices).toContainEqual(choice('Opus 4.6'));
            noActions(x);
            expect(result.modelChoices).not.toContainEqual(choice('Fable 5.1'));
          });
        }

        for (const drift of ['purchase_label', 'purchase_role', 'disabled', 'removed', 'replacement']) {
          test(`eligibility ${drift} during child dismissal fails without parent Escape or catalog publication`, async () => {
            const x = setup();
            const events = distinctClose(x, () => {
              if (drift === 'purchase_label' || drift === 'purchase_role') x.fable.append(new Node('P', {}, 'Buy credits'));
              if (drift === 'purchase_role') { x.fable.values.role = 'menuitem'; delete x.fable.values['aria-checked']; }
              if (drift === 'disabled') x.fable.values['aria-disabled'] = 'true';
              if (drift === 'removed' || drift === 'replacement') x.fable.connected = false;
              if (drift === 'replacement') x.picker.add(x.picker.menu, 'Fable 5.1', '');
            });
            const result = await advance(x.f);
            expect(result.error).toBe('model_unverified'); expect(result.modelChoices).toBeUndefined();
            expect(events).toEqual(['child']);
            await x.f.run('discoverModels');
            expect(events).toEqual(['child']);
            expect(x.picker.trigger.clicks).toBe(1); expect(x.picker.secondary!.clicks).toBe(1); noActions(x);
          });
        }

        test('new hidden or inert purchase labels do not change ordinary eligibility during close', async () => {
          const x = setup();
          const events = distinctClose(x, () => {
            for (const values of [{ 'aria-hidden': 'true' }, { inert: '' }]) {
              const wrapper = new Node('SECTION'); wrapper.append(new Node('P', values, 'Buy credits')); x.opus.append(wrapper);
            }
          });
          const result = await advance(x.f);
          expect(result.error).toBeUndefined(); expect(result.modelChoices).toContainEqual(choice('Opus 5.5'));
          expect(result.modelChoices).toContainEqual(choice('Opus 4.6'));
          expect(events).toEqual(['child', 'parent']); noActions(x);
        });
      });
    }

    if (provider === 'claude') {
      const expectedModelChoice = { key: 'Opus 5', label: 'Opus 5' };
      const prompt = 'Offline synthetic display marker\n\n' + markerLine;
      async function submitted() {
        const { f, picker } = setup();
        picker.add(picker.nested, 'Opus 5');
        let selection: any;
        for (let index = 0; index < 5; index++) {
          selection = await f.run('selectModel', { modelChoice: expectedModelChoice });
          if (selection.selected) break;
        }
        expect(selection.selected).toBe(true);
        expect((await f.run('insert', { expectedModelChoice, prompt })).inserted).toBe(true);
        expect((await f.run('submit', { expectedModelChoice, prompt })).submitted).toBe(true);
        f.messages.append(f.article);
        const before = await f.run('inspect', { expectedModelChoice });
        expect(before.firstUserVerified).toBe(true);
        expect(before.modelEvidence.selected).toEqual(expectedModelChoice);
        expect(f.send.clicks).toBe(1);
        return { f, picker, before, triggerClicks: picker.trigger.clicks, waits: f.delays.length };
      }

      // Expire only the new detached-header wait. The native clock is a negative
      // deadline, never restored model evidence or permission to retry Send.
      async function expiredDetachedRead(x: any) {
        const clocks: any[] = [];
        x.f.window.webkit.messageHandlers.computaModelClock = { postMessage: (request: any) => { clocks.push(request); return Promise.resolve(true); } };
        const result = await x.f.run('inspect', { expectedModelChoice, operationID: 'b90afc30-7aee-411e-b8b4-4efeafceddb1' });
        expect(clocks).toHaveLength(1); expect(clocks[0].milliseconds).toBeGreaterThan(0); expect(clocks[0].milliseconds).toBeLessThanOrEqual(1800);
        return result;
      }

      describe('Claude post-submission header diagnostics', () => {
        for (const variant of ['detached', 'display_none', 'visibility_hidden', 'aria_label_removed', 'new_label_prefix', 'nonbutton_layout', 'scan_cap']) {
          test(`${variant} retains zero-trigger rejection with only detached-header bounded settling`, async () => {
            const x = await submitted();
            if (variant === 'detached') x.picker.trigger.connected = false;
            if (variant === 'display_none') x.picker.trigger.values.hidden = '';
            if (variant === 'visibility_hidden') x.picker.trigger.values.visibility = 'hidden';
            if (variant === 'aria_label_removed') delete x.picker.trigger.values['aria-label'];
            if (variant === 'new_label_prefix') x.picker.trigger.values['aria-label'] = 'Selected model Opus 5';
            if (variant === 'nonbutton_layout') x.picker.trigger.tagName = 'DIV';
            if (variant === 'scan_cap') {
              const noise = new Node('DIV');
              for (let i = 0; i < 256; i++) noise.append(new Node('BUTTON', { 'aria-label': 'Synthetic unrelated control' }));
              noise.parentElement = x.f.body; x.f.body.children.unshift(noise);
            }
            const result = variant === 'detached' ? await expiredDetachedRead(x) : await x.f.run('inspect', { expectedModelChoice });
            expect(result.error).toBe('model_unverified');
            expect(result.modelDiagnostic).toMatchObject({ trigger: null, triggerCount: 0, triggerCandidates: [],
              readStage: variant === 'detached' ? 'trigger_remount_timeout' : 'initial_observation', readContext: { scope: 'action_precheck', action: 'inspect' },
              readAttempt: { observedProof: false, primaryOpened: false, secondaryOpened: false, closeAttempted: false } });
            expect(result.modelEvidence).toBeUndefined();
            const facts = result.modelDiagnostic.lastModelTrigger;
            expect(facts.scope).toBe('same_context');
            expect(facts.connected).toBe(variant !== 'detached');
            expect(facts.physical).toBe(!['detached', 'display_none', 'visibility_hidden'].includes(variant));
            expect(facts.labelKind).toBe(variant === 'aria_label_removed' ? 'missing' : variant === 'new_label_prefix' ? 'other' : 'recognized');
            expect(facts.nodeKind).toBe(variant === 'nonbutton_layout' ? 'other' : 'button');
            expect(facts.inTriggerScan).toBe(!['aria_label_removed', 'nonbutton_layout', 'scan_cap'].includes(variant));
            expect(facts.triggerScanAtLimit).toBe(variant === 'scan_cap');
            expect(JSON.stringify(facts).length).toBeLessThan(400);
            expect(result.text).toBeUndefined();
            expect(x.f.delays.length).toBe(x.waits);
            expect(x.f.send.clicks).toBe(1); expect(x.picker.trigger.clicks).toBe(x.triggerClicks);
          });
        }
        for (const variant of ['disabled', 'inert', 'unknown_effort_suffix']) {
          test(`${variant} alone differs from the retained zero-candidate observation`, async () => {
            const x = await submitted();
            if (variant === 'disabled') x.picker.trigger.disabled = true;
            if (variant === 'inert') x.picker.trigger.values.inert = '';
            if (variant === 'unknown_effort_suffix') x.picker.trigger.values['aria-label'] = 'Model: Opus 5 Unobserved';
            const result = await x.f.run('inspect', { expectedModelChoice });
            expect(result.error).toBe('model_unverified');
            expect(result.modelDiagnostic.triggerCandidates.length).toBe(1);
            expect(result.modelDiagnostic.triggerCount).toBe(variant === 'unknown_effort_suffix' ? 0 : 1);
            expect(x.f.send.clicks).toBe(1); expect(x.picker.trigger.clicks).toBe(x.triggerClicks);
          });
        }
        test('an expired detached read is terminal; later exact proof is independently recomputed', async () => {
          const x = await submitted();
          x.picker.trigger.connected = false;
          const missing = await expiredDetachedRead(x);
          expect(missing.error).toBe('model_unverified');
          expect(missing.modelEvidence).toBeUndefined();
          expect(x.f.delays.length).toBe(x.waits);
          // Offline later read only, not an authorized app/provider retry.
          x.picker.trigger.connected = true;
          const restored = await x.f.run('inspect', { expectedModelChoice });
          expect(restored.error).toBeUndefined(); expect(restored.firstUserVerified).toBe(true);
          expect(restored.firstUserFingerprint).toBe(x.before.firstUserFingerprint);
          expect(restored.modelEvidence.selected).toEqual(expectedModelChoice);
          expect(x.f.send.clicks).toBe(1); expect(x.picker.trigger.clicks).toBe(x.triggerClicks);
        });
        test('restoration with a different model cannot use the cached selection', async () => {
          const x = await submitted();
          x.picker.trigger.connected = false;
          expect((await expiredDetachedRead(x)).error).toBe('model_unverified');
          x.picker.trigger.connected = true; x.picker.selected('Sonnet 5');
          const mismatch = await x.f.run('inspect', { expectedModelChoice });
          expect(mismatch.error).toBe('model_mismatch'); expect(mismatch.text).toBeUndefined();
          expect(x.f.send.clicks).toBe(1); expect(x.picker.trigger.clicks).toBe(x.triggerClicks);
        });
      });

      const shared = "const input = { provider: 'claude' };\n" + readFileSync(new URL('./embedded-model-choice-helper.js', import.meta.url), 'utf8');
      const diagnose = new Function('globalThis', 'document', 'state', shared + '\nreturn websiteClaudeModelTriggerDiagnostic(state);');
      const remember = new Function('globalThis', 'document', 'provider', 'trigger', 'owner', 'url', shared + '\nwebsiteClaudeRememberModelTrigger(provider, trigger, owner, url);');
      const privateOwner = 'f33c8869-a5d3-4b9d-b29e-7b6f591a8e30';
      function rawFixture() {
        const node = new Node('BUTTON', {'aria-label':'Model: Opus 5 High'});
        const document = {URL:'https://claude.ai/new?incognito'};
        const world:any = {__computaModelOwner:privateOwner};
        const state = {physical:() => true, visible:() => true, outside:() => true, triggerScan:[node]};
        return {node, document, world, state};
      }
      describe('finite diagnostic projection and noninterference', () => {
        test('no recorded current proof preserves unknown rather than false/zero', () => {
          const x = rawFixture(), output = diagnose(x.world,x.document,x.state);
          expect(output.scope).toBe('missing');
          expect(Object.values(output).filter(v => v === null).length).toBe(8);
        });
        for (const drift of ['owner','document','URL']) test(`${drift} does not disclose or borrow another context's node`, () => {
          const x = rawFixture(); remember(x.world,x.document,'claude',x.node,privateOwner,x.document.URL);
          if(drift==='owner') x.world.__computaModelOwner='foreign-owner';
          if(drift==='document') x.world.__computaClaudeLastModelTrigger.document={URL:x.document.URL};
          if(drift==='URL') x.document.URL+='&changed';
          const output=diagnose(x.world,x.document,x.state);
          expect(output.scope).toBe('different_context'); expect(output.connected).toBeNull(); expect(output.labelKind).toBeNull();
        });
        test('hostile values never serialize raw labels, roles, IDs, content or oversized strings', () => {
          const x=rawFixture();remember(x.world,x.document,'claude',x.node,privateOwner,x.document.URL);
          x.node.tagName='PRIVATE_TAG';x.node.values.role='PRIVATE_ROLE';x.node.values.id='PRIVATE_ID';x.node.text='PRIVATE_BODY';
          for(const label of ['PRIVATE_SECRET', 'x'.repeat(100000), 'Model: PRIVATE_SECRET', 'Select ChatGPT model']) {
            x.node.values['aria-label']=label;
            const output=diagnose(x.world,x.document,x.state), serialized=JSON.stringify(output);
            expect(Object.keys(output).sort()).toEqual(['kind','scope','connected','physical','visible','nodeKind','labelKind','authored','inTriggerScan','triggerScanAtLimit'].sort());
            expect(serialized).not.toContain('PRIVATE');expect(serialized.length).toBeLessThan(400);
            expect(['other','known_prefix_unrecognized']).toContain(output.labelKind);expect(output.nodeKind).toBe('other');
          }
        });
        test('diagnostic collection exceptions remain finite unknowns', () => {
          const x=rawFixture();remember(x.world,x.document,'claude',x.node,privateOwner,x.document.URL);
          x.node.getAttribute=() => {throw new Error('PRIVATE_ERROR');};
          const output=diagnose(x.world,x.document,x.state);
          expect(output.scope).toBe('unavailable');expect(output.connected).toBeNull();expect(JSON.stringify(output)).not.toContain('PRIVATE');
        });
        test('record write exceptions cannot alter successful inspection or add actions', async () => {
          const x=await submitted();
          Object.defineProperty(x.f.world,'__computaClaudeLastModelTrigger',{configurable:true,get:()=>undefined,set:()=>{throw new Error('PRIVATE_ERROR');}});
          const result=await x.f.run('inspect',{expectedModelChoice});
          expect(result.error).toBeUndefined();expect(result.firstUserVerified).toBe(true);expect(result.modelEvidence.selected).toEqual(expectedModelChoice);
          expect(x.f.send.clicks).toBe(1);expect(x.picker.trigger.clicks).toBe(x.triggerClicks);
        });
        test('forged diagnostic state cannot promote missing model evidence or emit a response', async () => {
          const x=await submitted();
          x.f.world.__computaClaudeLastModelTrigger={owner:privateOwner,document:x.f.document,url:x.f.document.URL,node:x.picker.trigger};
          x.picker.trigger.connected=false;
          const result=await expiredDetachedRead(x);
          expect(result.error).toBe('model_unverified');expect(result.modelEvidence).toBeUndefined();expect(result.text).toBeUndefined();
          expect(x.f.send.clicks).toBe(1);expect(x.picker.trigger.clicks).toBe(x.triggerClicks);
        });
        test('other providers cannot acquire a Claude diagnostic reference', () => {
          for (const other of ['chatgpt', 'gemini']) {
            const x = rawFixture();
            remember(x.world, x.document, other, x.node, privateOwner, x.document.URL);
            expect(x.world.__computaClaudeLastModelTrigger).toBeUndefined();
          }
        });
      });
    }

    if (provider === 'claude') test('discovery excludes credits-gated rows without excluding enabled Opus choices', async () => {
      const { f, picker } = setup();
      const fable = picker.add(picker.menu, 'Fable 5.1', 'For your toughest challenges');
      fable.append(new Node('SPAN', {}, 'Requires usage credits'), new Node('BUTTON', {}, 'Buy credits'));
      const olderFable = picker.add(picker.nested, 'Fable 5', '');
      olderFable.append(new Node('SPAN', {}, 'Requires usage credits'), new Node('BUTTON', {}, 'Buy credits'));
      const opus = picker.add(picker.menu, 'Opus 5.5', 'For complex work and everyday tasks');
      const olderOpus = picker.add(picker.nested, 'Opus 4.6', '');
      const result = await advance(f, 'discoverModels');
      expect(result.modelChoices).toContainEqual(choice('Opus 5.5'));
      expect(result.modelChoices).toContainEqual(choice('Opus 4.6'));
      expect(result.modelChoices.some((item: any) => item.label.startsWith('Fable '))).toBe(false);
      expect([fable, olderFable, opus, olderOpus].every(row => row.clicks === 0)).toBe(true);
      expect((await advance(f, 'selectModel', { modelChoice: choice('Fable 5.1') })).error).toBe('model_unavailable');
      expect(fable.clicks).toBe(0);
    });

    if (provider === 'claude') test('credits exclusion is exact, visible and scoped to its own model row', async () => {
      const { f, picker } = setup();
      picker.menu.append(new Node('BUTTON', {}, 'Buy credits'));
      const opus = picker.add(picker.menu, 'Opus 5.5', 'This description mentions Buy credits without requiring it');
      opus.append(new Node('SPAN', {}, 'Requires usage credits'), new Node('SPAN', { hidden: '' }, 'Buy credits'));
      const result = await advance(f, 'discoverModels');
      expect(result.modelChoices).toContainEqual(choice('Opus 5.5'));
      expect(result.modelChoices).toContainEqual(choice('Sonnet 5.5'));
      expect(opus.clicks).toBe(0);
    });


    if (provider === 'claude') test('Claude choices require an owned selectable row and can include entitled Fable', async () => {
      for (const attributes of [
        { role: 'menuitem' }, { role: 'menuitemradio' }, { role: 'radio', 'aria-checked': 'mixed' },
        { role: 'option', 'aria-checked': 'false' }, { role: 'option', 'aria-selected': 'invalid' },
      ]) {
        const { f, picker } = setup();
        const unavailable = picker.add(picker.menu, 'Fable 5.1', '');
        delete unavailable.values['aria-checked'];
        Object.assign(unavailable.values, attributes);
        const action = picker.add(picker.nested, 'Opus 5', '', { role: 'menuitem' });
        const entitled = picker.add(picker.nested, 'Fable 5', '', { role: 'radio', 'aria-checked': 'false' });
        const option = picker.add(picker.menu, 'Haiku 5.5', '', { role: 'option', 'aria-selected': 'false' });
        const found = await advance(f, 'discoverModels');
        expect(found.error).toBeUndefined();
        expect(found.modelChoices).not.toContainEqual(choice('Fable 5.1'));
        expect(found.modelChoices).not.toContainEqual(choice('Opus 5'));
        expect(found.modelChoices).toContainEqual(choice('Fable 5'));
        expect(found.modelChoices).toContainEqual(choice('Haiku 5.5'));
        expect([unavailable, action, entitled, option].every(o => o.clicks === 0)).toBe(true);
        const selected = await advance(f, 'selectModel', { modelChoice: choice('Fable 5.1') });
        expect(selected.error).toBe('model_unavailable');
        expect(unavailable.clicks).toBe(0); expect(f.send.clicks).toBe(0);
      }
      const { f, picker } = setup();
      const genuine = picker.add(picker.nested, 'Fable 5', '', { role: 'menuitemradio', 'aria-checked': 'false' });
      const result = await advance(f, 'selectModel', { modelChoice: choice('Fable 5') });
      expect(result.selected).toBe(true); expect(result.modelEvidence.selected).toEqual(choice('Fable 5'));
      expect(genuine.clicks).toBe(1); expect(f.send.clicks).toBe(0);
    });

    if (provider === 'claude') test('Claude purchase exclusion reads exact visible labels on any element tag', async () => {
      for (const tag of ['P', 'LABEL', 'SMALL', 'STRONG', 'EM', 'CREDITS-LABEL']) {
        const { f, picker } = setup();
        const fable = picker.add(picker.menu, 'Fable 5.1', 'For your toughest challenges');
        fable.append(new Node(tag, {}, 'Buy credits'));
        const olderFable = picker.add(picker.nested, 'Fable 5', '');
        olderFable.append(new Node(tag, { 'aria-label': '  Buy   credits  ' }, 'Purchase'));
        const opus = picker.add(picker.menu, 'Opus 5.5', 'For complex work and everyday tasks');
        const olderOpus = picker.add(picker.nested, 'Opus 4.6', '');
        const result = await advance(f, 'discoverModels');
        expect(result.error).toBeUndefined();
        expect(result.modelChoices).toContainEqual(choice('Opus 5.5'));
        expect(result.modelChoices).toContainEqual(choice('Opus 4.6'));
        expect(result.modelChoices.some((item: any) => item.label.startsWith('Fable '))).toBe(false);
        expect([fable, olderFable, opus, olderOpus].every(row => row.clicks === 0)).toBe(true);
        expect(f.composer.textContent).toBe(''); expect(f.send.clicks).toBe(0);
        expect((await advance(f, 'selectModel', { modelChoice: choice('Fable 5.1') })).error).toBe('model_unavailable');
        expect(fable.clicks).toBe(0); expect(f.send.clicks).toBe(0);
      }
    });

    if (provider === 'claude') test('Claude purchase text in hidden or foreign scopes cannot exclude an enabled row', async () => {
      const { f, picker } = setup();
      picker.menu.append(new Node('LABEL', {}, 'Buy credits'));
      const opus = picker.add(picker.menu, 'Opus 5.5', 'This description mentions Buy credits without requiring it');
      for (const values of [{ hidden: '' }, { 'aria-hidden': 'true' }, { inert: '' }])
        opus.append(new Node('LABEL', values, 'Buy credits'));
      const foreign = new Node('DIV', { role: 'option', 'aria-disabled': 'true' });
      foreign.append(new Node('LABEL', {}, 'Buy credits'));
      const wrapper = new Node('SECTION'); wrapper.append(foreign); opus.append(wrapper);
      const fable = picker.add(picker.nested, 'Fable 5', '');
      fable.append(new Node('LABEL', {}, 'Buy credits'));
      const result = await advance(f, 'discoverModels');
      expect(result.error).toBeUndefined();
      expect(result.modelChoices).toContainEqual(choice('Opus 5.5'));
      expect(result.modelChoices).toContainEqual(choice('Sonnet 5.5'));
      expect(result.modelChoices).not.toContainEqual(choice('Fable 5'));
      expect(opus.clicks).toBe(0); expect(fable.clicks).toBe(0);
      expect(f.composer.textContent).toBe(''); expect(f.send.clicks).toBe(0);
    });

    if (provider === 'claude') test('Claude purchase exclusion requires exact own rendered or accessible label', async () => {
      for (const label of ['Buy credits later', 'Do not Buy credits', 'Requires usage credits', 'buy credits']) {
        const { f, picker } = setup();
        const opus = picker.add(picker.menu, 'Opus 5.5', '');
        opus.append(new Node('P', {}, label));
        const result = await advance(f, 'discoverModels');
        expect(result.error).toBeUndefined(); expect(result.modelChoices).toContainEqual(choice('Opus 5.5'));
        expect(opus.clicks).toBe(0); expect(f.send.clicks).toBe(0);
      }
      const { f, picker } = setup();
      const fable = picker.add(picker.menu, 'Fable 5.1', '');
      const label = new Node('LABEL', {}, 'Buy '); label.append(new Node('STRONG', {}, 'credits')); fable.append(label);
      const result = await advance(f, 'discoverModels');
      expect(result.modelChoices).not.toContainEqual(choice('Fable 5.1'));
      expect(fable.clicks).toBe(0); expect(f.send.clicks).toBe(0);
    });

    if (provider === 'claude') test('Claude nested hidden and inert purchase text never becomes an ancestor purchase label', async () => {
      for (const values of [{ hidden: '' }, { 'aria-hidden': 'true' }, { inert: '' }]) {
        const { f, picker } = setup();
        const opus = picker.add(picker.menu, 'Opus 5.5', '');
        const section = new Node('SECTION'), wrapper = new Node('DIV');
        wrapper.append(new Node('LABEL', values, 'Buy credits')); section.append(wrapper); opus.append(section);
        const result = await advance(f, 'discoverModels');
        expect(result.error).toBeUndefined(); expect(result.modelChoices).toContainEqual(choice('Opus 5.5'));
        expect(opus.clicks).toBe(0); expect(f.composer.textContent).toBe(''); expect(f.send.clicks).toBe(0);
      }
    });

    if (provider === 'claude') test('Claude visible purchase text remains exact when mixed with hidden descendants', async () => {
      const { f, picker } = setup();
      const fable = picker.add(picker.menu, 'Fable 5.1', '');
      const label = new Node('LABEL', {}, 'Buy ');
      label.append(new Node('SPAN', { 'aria-hidden': 'true' }, 'IGNORED'), new Node('STRONG', {}, 'credits'));
      fable.append(label);
      const result = await advance(f, 'discoverModels');
      expect(result.error).toBeUndefined(); expect(result.modelChoices).not.toContainEqual(choice('Fable 5.1'));
      expect(fable.clicks).toBe(0); expect(f.composer.textContent).toBe(''); expect(f.send.clicks).toBe(0);
    });

    if (provider === 'claude') test('Claude reads the exact visible purchase label independently of a different accessible name', async () => {
      for (const variant of ['explicit', 'split', 'accessibleOnly', 'hidden', 'foreign', 'footer', 'creditRequirementOnly', 'entitled']) {
        const { f, picker } = setup();
        const row = picker.add(picker.menu, 'Fable 5.1', '');
        const offer = new Node('BUTTON', { 'aria-label': variant === 'accessibleOnly' ? 'Buy credits' : 'Billing details' },
          variant === 'split' ? 'Buy ' : variant === 'accessibleOnly' ? 'Details' : 'Buy credits');
        if (variant === 'split') offer.append(new Node('STRONG', {}, 'credits'));
        if (variant === 'hidden') offer.values.hidden = '';
        if (variant !== 'entitled') row.append(new Node('SPAN', {}, 'Requires usage credits'));
        if (variant === 'footer') picker.menu.append(new Node('P', {}, 'Model access uses usage credits billed separately.'));
        if (variant === 'foreign') picker.menu.append(offer);
        else if (!['footer','creditRequirementOnly','entitled'].includes(variant)) row.append(offer);
        const result = await advance(f, 'discoverModels');
        expect(result.error).toBeUndefined();
        expect(result.modelChoices.some((item: any) => item.key === 'Fable 5.1')).toBe(!['explicit','split','accessibleOnly'].includes(variant));
        expect(row.clicks).toBe(0); expect(offer.clicks).toBe(0); expect(f.send.clicks).toBe(0);
      }
    });

    if (provider === 'claude') test('Claude hidden fragments and truncated descendants cannot manufacture purchase text', async () => {
      for (const values of [{ 'aria-hidden': 'true' }, { inert: '' }]) {
        const { f, picker } = setup();
        const opus = picker.add(picker.menu, 'Opus 5.5', '');
        const label = new Node('LABEL', {}, 'Buy '); label.append(new Node('STRONG', values, 'credits')); opus.append(label);
        const result = await advance(f, 'discoverModels');
        expect(result.error).toBeUndefined(); expect(result.modelChoices).toContainEqual(choice('Opus 5.5'));
        expect(opus.clicks).toBe(0); expect(f.composer.textContent).toBe(''); expect(f.send.clicks).toBe(0);
      }
      const { f, picker } = setup();
      const opus = picker.add(picker.menu, 'Opus 5.5', '');
      const label = new Node('LABEL', {}, 'Buy' + ' '.repeat(256) + 'credits'); opus.append(label);
      const result = await advance(f, 'discoverModels');
      expect(result.error).toBeUndefined(); expect(result.modelChoices).toContainEqual(choice('Opus 5.5'));
      expect(opus.clicks).toBe(0); expect(f.send.clicks).toBe(0);
    });

    if (provider === 'chatgpt') test('initial Astra caption only opens inspection and cannot prove a family or effort', async () => {
      for (const action of ['selectModel', 'discoverModels']) {
        const { f, picker } = setup(false, { versionedHeader: true });
        picker.primary.text = 'GPT-6.3 Astra';
        const alias = new Node('DIV', {role:'menuitemradio', 'aria-checked':'true'}, 'Latest');
        for (const node of picker.familyOptions) node.values['aria-checked'] = 'false';
        picker.familyOptions.push(alias);
        const result = await advance(f, action, action === 'selectModel' ? { modelChoice: choice('Extra High') } : {});
        expect(result.error).toBeUndefined();
        expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6.2');
        expect(result.modelEvidence.chatSelection.power.key).toBe(action === 'selectModel' ? 'extra-high' : 'medium');
        expect(alias.clicks).toBe(0);
        expect(picker.familyOptions[0].clicks).toBe(1);
        if (action === 'selectModel') {
          picker.primary.text = 'GPT-6.3 Astra';
          const clicks = picker.trigger.clicks;
          expect((await f.run('verifyModel', { expectedModelChoice: choice('Extra High') })).error).toBeDefined();
          expect(picker.trigger.clicks).toBe(clicks);
        }
        expect(f.composer.textContent).toBe('');
      }
    });

    if (provider === 'chatgpt') test('initial Astra caption requires a live Power panel and an exact version', async () => {
      for (const label of ['GPT-6.3 Astra', 'GPT-6.03 Astra', 'GPT-6.3 Astra Work', 'GPT-6.3 Astra Pro']) {
        const { f, picker } = setup();
        picker.showFamily(); picker.close(); picker.primary.text = label;
        const result = await advance(f, 'selectModel', { modelChoice: choice('Extra High') });
        expect(result.error).toBe('model_unverified');
        if (label !== 'GPT-6.3 Astra') expect(picker.trigger.clicks).toBe(0);
        expect(picker.slider.events).toHaveLength(0);
        expect(picker.familyOptions.every(node => !node.clicks)).toBe(true);
        expect(f.composer.textContent).toBe('');
      }
    });

    if (provider === 'chatgpt') {
      const familyFirst = (stayOpen: boolean) => {
        const { f, picker } = setup(false, { versionedHeader: true, parentReturnAfterSelection: stayOpen });
        const alias = new Node('DIV', {role:'menuitemradio','aria-checked':'false'}, 'Latest');
        for (const node of picker.familyOptions) node.values['aria-checked'] = 'false';
        picker.familyOptions.push(alias);
        const open = picker.trigger.onClick;
        picker.trigger.onClick = () => {
          if (!picker.familyOptions[0].clicks) {
            picker.showFamily();
            picker.powerView.values.hidden = '';
            picker.primary.text = 'GPT-6.3 Astra';
          } else open();
        };
        picker.primary.text = 'GPT-6.3 Astra';
        const select = picker.familyOptions[0].onClick;
        picker.familyOptions[0].onClick = () => {
          delete picker.powerView.values.hidden;
          select();
          if (!stayOpen) { picker.showPower(); picker.close(); }
        };
        return { f, picker, alias };
      };
      test('family first picker selects one plain model then proves effort and family again', async () => {
        for (const stayOpen of [true, false]) for (const action of ['selectModel', 'discoverModels']) {
          const { f, picker, alias } = familyFirst(stayOpen);
          const result = await advance(f, action, action === 'selectModel' ? { modelChoice: choice('Extra High') } : {});
          expect(result.error).toBeUndefined();
          expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6.2');
          expect(result.modelEvidence.chatSelection.power.key).toBe(action === 'selectModel' ? 'extra-high' : 'medium');
          expect(picker.familyOptions[0].clicks).toBe(1);
          expect(alias.clicks).toBe(0);
          expect(picker.secondary.clicks).toBe(1);
          expect(f.composer.textContent).toBe('');
        }
      });
      test('family first picker cannot retry a drifted choice or infer power from a family', async () => {
        for (const change of ['alias', 'drift', 'disabled', 'lostPower', 'unknown']) {
          const { f, picker, alias } = familyFirst(true);
          const newest = picker.familyOptions[0];
          if (change === 'alias') alias.values['aria-checked'] = 'true';
          if (change === 'disabled') picker.slider.values['aria-disabled'] = 'true';
          if (change === 'unknown') picker.primary.text = 'Other model';
          if (change === 'drift') picker.secondary.onClick = () => { picker.selected('GPT-5.5'); picker.showFamily(); };
          if (change === 'lostPower') newest.onClick = () => { picker.selected('GPT-6.2'); picker.close(); };
          const result = await advance(f, 'selectModel', { modelChoice: choice('Extra High') });
          expect(result.error).toBeDefined();
          expect(result.modelEvidence).toBeUndefined();
          expect(newest.clicks).toBe(['alias','unknown'].includes(change) ? 0 : 1);
          expect(picker.familyOptions.slice(1).every(node => !node.clicks)).toBe(true);
          expect(f.composer.textContent).toBe('');
        }
      });
    }

    if (provider === 'chatgpt') test('a versioned caption is checked against the independently observed family and power', async () => {
      const { f, picker } = setup(false, { versionedHeader: true });
      const result = await advance(f, 'selectModel', { modelChoice: choice('Medium') });
      expect(result.modelEvidence?.chatSelection.family.label).toBe('GPT-6.2');
      expect(result.modelEvidence?.chatSelection.power.label).toBe('Medium');
      expect(picker.primary.text).toBe('6.2 Medium');
      picker.primary.text = '5.5 Medium';
      expect((await f.run('verifyModel', { expectedModelChoice: choice('Medium') })).error).toBe('model_mismatch');
      expect(f.composer.textContent).toBe('');

      const other = setup(false, { versionedHeader: true });
      other.picker.primary.text = '6.2 High';
      expect((await advance(other.f, 'discoverModels')).error).toBeDefined();
      expect(other.f.composer.textContent).toBe('');
    });

    if (provider === 'chatgpt') test('a checked Latest alias requires selecting and verifying the newest numbered family', async () => {
      const { f, picker } = setup();
      const alias = new Node('DIV', {role:'menuitemradio', 'aria-checked':'true'}, 'Latest');
      for (const node of picker.familyOptions) node.values['aria-checked'] = 'false';
      picker.familyOptions.push(alias);
      const result = await advance(f, 'discoverModels');
      expect(result.modelEvidence?.chatSelection.family.label).toBe('GPT-6');
      expect(result.modelEvidence.chatSelection.automaticFamily.offered).not.toContain('Latest');
      expect(picker.familyOptions[0].clicks).toBe(1);
      expect(alias.clicks).toBe(0);
      expect(f.composer.textContent).toBe('');
    });
    if (provider === 'chatgpt') test('discovery resolves the newest plain family and never advertises Sol or a literal Latest', async () => {
      const { f, picker } = setup(); picker.selected('GPT-5.6 Sol');
      const sol = picker.familyOptions[1], newest = picker.familyOptions[0];
      const result = await advance(f, 'discoverModels');
      expect(result.modelChoices).toEqual(['Instant', 'Medium', 'High', 'Extra High', 'GPT-6 Pro'].map(choice));
      expect(result.modelEvidence.chatSelection.family).toEqual({ key: 'GPT-6', label: 'GPT-6' });
      expect(result.modelEvidence.chatSelection.automaticFamily.offered).toEqual(['GPT-6', 'GPT-5.5']);
      expect(newest.clicks).toBe(1); expect(sol.clicks).toBe(0);
      expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      const before = picker.trigger.clicks;
      expect((await f.run('discoverModels')).modelChoices).toEqual(result.modelChoices);
      expect(picker.trigger.clicks).toBe(before);
      const fresh = setup(); fresh.picker.selected('GPT-5.6 Sol');
      expect((await advance(fresh.f, 'selectModel', { modelChoice: choice('Pro') })).modelEvidence.selected).toEqual(choice('Pro'));
      expect(sol.clicks).toBe(0); expect(newest.clicks).toBe(1);
    });

    test('one exact choice is clicked once and reinspection confirms its website label', async () => {
      const { f, picker } = setup();
      const result = await advance(f, 'selectModel', { modelChoice: choice(target) });
      expect(result).toMatchObject({ selected: true, modelEvidence: { selected: choice(target), verification: 'website_selection' } });
      const selected = picker.options.find((option: any) => option.children[0].text === target);
      expect(selected.clicks).toBe(1);
      expect((await f.run('verifyModel', { expectedModelChoice: choice(target) })).modelEvidence.selected).toEqual(choice(target));
      expect(await f.run('selectModel', { modelChoice: choice(target) })).toMatchObject({ selected: true });
      expect(selected.clicks).toBe(1);
      expect(picker.options.reduce((sum: number, option: any) => sum + option.clicks, 0)).toBe(1);
    });

    test('picker hydration waits for events without clicking or treating composer readiness as model proof', async () => {
      const { f, picker } = setup(); picker.trigger.connected = false;
      for (let step = 0; step < 3; step++) {
        const result = await f.run('discoverModels');
        expect(result.pending).toBe(true);
        if (provider !== 'chatgpt') expect(result.modelDiagnostic).toMatchObject({ triggerCount: 0, triggerCandidates: [] });
      }
      expect(picker.trigger.clicks).toBe(0);
      picker.trigger.connected = true;
      expect((await advance(f, 'discoverModels')).modelChoices.length).toBeGreaterThan(0);
      expect(picker.trigger.clicks).toBeLessThanOrEqual(provider === 'chatgpt' ? 3 : 2);
    });

    test('successful discovery retains bounded menu-shape evidence before it closes the picker', async () => {
      const { f, picker } = setup();
      const result = await advance(f, 'discoverModels');
      expect(result.modelDiagnostic.triggerCount).toBe(1);
      expect(result.modelDiagnostic.associatedMenus.every((menu: any) => menu.visible)).toBe(true);
      expect(result.modelDiagnostic.candidates.some((candidate: any) => candidate.primaryFamily === (provider === 'chatgpt' ? 'GPT-6' : initial))).toBe(true);
      expect(result.modelDiagnostic.rawFamilySummary.some((candidate: any) => candidate.primaryFamily === (provider === 'chatgpt' ? 'GPT-6' : initial))).toBe(true);
      expect(JSON.stringify(result.modelDiagnostic).length).toBeLessThanOrEqual(8192);
      expect(picker.menu.values.hidden).toBe('');
    });

    if (provider === 'gemini') test('Gemini mode triggers support the observed label without an optional brand', async () => {
      for (const label of ['Open mode picker, currently Pro', 'Open mode picker, currently Flash',
        'Open mode picker, currently 3.1 Pro', 'Open mode picker, currently Gemini Pro']) {
        const { f, picker } = setup(); picker.trigger.values['aria-label'] = label;
        const result = await advance(f, 'discoverModels');
        expect(result.modelChoices).toEqual(['3.5 Flash-Lite', '3.8 Flash', '3.1 Pro'].map(choice));
        expect(result.modelDiagnostic.triggerCount).toBe(1);
        expect(result.modelDiagnostic.triggerCandidates[0].safeLabel).toBe(label);
        expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      }
    });

    if (provider === 'claude') test('the observed Haiku Extended effort suffix verifies the same family and is not a model choice', async () => {
      const { f, picker } = setup(); picker.selected('Haiku 4.5');
      picker.trigger.values['aria-label'] = 'Model: Haiku 4.5 Extended';
      expect((await f.run('verifyModel', { expectedModelChoice: choice('Haiku 4.5') })).modelEvidence.selected).toEqual(choice('Haiku 4.5'));
      const result = await advance(f, 'discoverModels');
      expect(result.modelDiagnostic.triggerCandidates[0].safeLabel).toBe('Model: Haiku 4.5 Extended');
      expect(result.modelChoices.some((model: any) => model.label.includes('Extended'))).toBe(false);
      picker.trigger.values['aria-label'] = 'Model: Haiku 4.5 PRIVATE EFFORT';
      expect((await f.run('verifyModel', { expectedModelChoice: choice('Haiku 4.5') })).error).toBe('model_unverified');
    });

    if (provider === 'gemini') {
      test('separate selected thinking effort neither invalidates nor proves the Gemini model', async () => {
        for (const effort of ['Low', 'High']) {
          const { f, picker } = setup(false, { genericHeader: true, geminiMenuitemMarkers: true });
          const row = new Node('BUTTON', { role: 'menuitem', class: 'selected' });
          row.append(new Node('SPAN', {}, effort), new Node('SPAN', {}, effort === 'Low' ? 'Quick and efficient' : 'Extra thorough'),
            new Node('GEM-ICON', { 'aria-label': 'Selected' }));
          picker.menu.append(row);
          expect(await advance(f, 'selectModel', { modelChoice: choice(target) })).toMatchObject({ selected: true,
            modelEvidence: { selected: choice(target), source: 'selected_model_indicator' } });
          expect((await f.run('verifyModel', { expectedModelChoice: choice(target) })).modelEvidence)
            .toMatchObject({ selected: choice(target), source: 'selected_model_indicator' });
          expect(row.clicks).toBe(0);
          picker.open();
          for (const option of picker.options) {
            option.values.class = '';
            option.children = option.children.filter((node: any) => node.values['aria-label'] !== 'Selected');
          }
          expect((await f.run('verifyModel', { expectedModelChoice: choice(target) })).error).toBe('model_unverified');
          expect(row.clicks).toBe(0);
        }
      });

      test('observed menuitem Selected icons and selected classes prove Gemini choices without radio attributes', async () => {
        const discovery = setup(false, { genericHeader: true, unmountMenus: true, geminiMenuitemMarkers: true });
        expect((await advance(discovery.f, 'discoverModels')).modelChoices)
          .toEqual(['3.5 Flash-Lite', '3.8 Flash', '3.1 Pro'].map(choice));
        const { f, picker } = setup(false, { genericHeader: true, unmountMenus: true, geminiMenuitemMarkers: true });
        expect(await advance(f, 'selectModel', { modelChoice: choice(target) })).toMatchObject({ selected: true,
          modelEvidence: { selected: choice(target), source: 'selected_model_indicator', verification: 'website_selection' } });
        const selected = picker.options.find((option: any) => option.children[0].text === target);
        expect(selected.clicks).toBe(1);
        expect((await f.run('verifyModel', { expectedModelChoice: choice(target) })).modelEvidence.source).toBe('selected_model_indicator');
        picker.selected(initial);
        expect((await f.run('verifyModel', { expectedModelChoice: choice(target) })).error).toBe('model_mismatch');
        expect(selected.clicks).toBe(1);
      });

      test('Gemini active and focused rows never override the separate Selected marker', async () => {
        const { f, picker } = setup(false, { genericHeader: true, geminiMenuitemMarkers: true });
        picker.options[0].values.class = 'ng-star-inserted active focused';
        expect((await f.run('verifyModel', { expectedModelChoice: choice(initial) })).modelEvidence)
          .toMatchObject({ selected: choice(initial), source: 'selected_model_indicator' });
        expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      });

      test('Gemini missing, duplicate, hidden and contradictory Selected indicators fail closed', async () => {
        for (const change of [
          (p: any, selected: any, marker: any) => { selected.children = selected.children.filter((node: any) => node !== marker); },
          (p: any, selected: any, marker: any) => { marker.values.hidden = ''; },
          (p: any, selected: any, marker: any) => { marker.values['aria-hidden'] = 'true'; },
          (p: any, selected: any) => { selected.append(new Node('GEM-ICON', { 'aria-label': 'Selected' })); },
          (p: any, selected: any) => { selected.values.class = 'ng-star-inserted focused'; },
          (p: any, selected: any) => { selected.values['aria-checked'] = 'false'; },
          (p: any, selected: any) => { selected.values['aria-selected'] = 'true'; },
          (p: any) => { p.options[0].values.class = 'selected'; p.options[0].append(new Node('GEM-ICON', { 'aria-label': 'Selected' })); },
          (p: any) => { p.options[0].append(new Node('GEM-ICON', { 'aria-label': 'Selected' })); },
          (p: any, selected: any) => { selected.children[0].text = 'Unknown family'; },
        ]) {
          const { f, picker } = setup(false, { genericHeader: true, geminiMenuitemMarkers: true }); picker.open();
          const selected = picker.options.find((option: any) => option.children[0].text === initial);
          const marker = selected.children.find((node: any) => node.values['aria-label'] === 'Selected');
          change(picker, selected, marker);
          expect((await f.run('verifyModel', { expectedModelChoice: choice(initial) })).error).toBe('model_unverified');
          expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
        }
      });
    }

    if (provider === 'claude') test('nested navigation labels survive decorative SVG content but need their own popup association', async () => {
      const { f, picker } = setup();
      const name = provider === 'chatgpt' ? 'Select model' : 'More models';
      delete picker.secondary.values['aria-label']; picker.secondary.values.role = 'menuitem';
      picker.secondary.append(new Node('SPAN', {}, name), new Node('SVG', {}, 'Decorative arrow text'));
      const result = await advance(f, 'discoverModels');
      expect(result.modelChoices.some((model: any) => model.label === target)).toBe(true);
      expect(picker.secondary.clicks).toBe(1);
      const ambiguous = setup(); ambiguous.picker.open();
      const second = new Node('DIV', { role: 'menuitem', 'aria-haspopup': 'menu' }); second.append(new Node('SPAN', {}, name));
      ambiguous.picker.menu.append(second);
      expect((await ambiguous.f.run('discoverModels')).error).toBe('model_unverified');
      expect(second.clicks).toBe(0); expect(ambiguous.picker.secondary.clicks).toBe(0);
      const detached = setup(); detached.picker.open();
      delete detached.picker.secondary.values['aria-haspopup'];
      expect(((await advance(detached.f, 'discoverModels')).modelChoices || []).some((model: any) => model.label === target)).toBe(false);
      expect(detached.picker.secondary.clicks).toBe(0);
    });

    test('diagnostic trigger labels expose only finite provider mode grammar', async () => {
      const { f, picker } = setup();
      const prefix = provider === 'chatgpt' ? 'Select ChatGPT model ' : provider === 'gemini' ? 'Open mode picker, currently ' : 'Model: ';
      picker.trigger.values['aria-label'] = prefix + 'PRIVATE ACCOUNT SENTINEL';
      let result = await f.run('modelDiagnostic');
      expect(result.modelDiagnostic.triggerCount).toBe(0);
      expect(result.modelDiagnostic.triggerCandidates[0].safeLabel).toBe(null);
      expect(JSON.stringify(result.modelDiagnostic)).not.toContain('PRIVATE');
      picker.trigger.values['aria-label'] = provider === 'chatgpt' ? 'Select ChatGPT model ' + '0'.repeat(10000)
        : provider === 'gemini' ? 'Open mode picker, currently ' + '0'.repeat(10000) + ' Pro' : 'Model: Sonnet ' + '0'.repeat(10000);
      result = await f.run('modelDiagnostic');
      expect(result.modelDiagnostic.triggerCount).toBe(0);
      expect(result.modelDiagnostic.triggerCandidates[0].safeLabel).toBe(null);
      expect(JSON.stringify(result.modelDiagnostic).length).toBeLessThanOrEqual(8192);
      expect(picker.trigger.clicks).toBe(0);
    });

    test('raw option diagnostics recognize nested family containers without granting selection authority', async () => {
      const { f, picker } = setup(); picker.open();
      const row = new Node('DIV', { role: 'menuitem', 'data-state': 'checked', 'aria-selected': 'true' });
      const label = new Node('DIV');
      const observedFamily = provider === 'chatgpt' ? 'GPT-6' : target;
      const split = Math.floor(observedFamily.length / 2);
      label.append(new Node('SPAN', {}, observedFamily.slice(0, split)), new Node('SPAN', {}, observedFamily.slice(split)));
      const marker = new Node('SVG', { 'aria-label': 'Selected', 'data-account-id': 'PRIVATE ACCOUNT' });
      row.append(label, marker, new Node('SPAN', {}, 'PRIVATE DESCRIPTION'));
      picker.menu.children.forEach((child: any) => { child.connected = false; });
      picker.menu.children = []; picker.menu.text = ''; picker.menu.append(row);
      if (picker.nested && picker.nested !== picker.menu) picker.nested.values.hidden = '';
      const result = await f.run('modelDiagnostic');
      expect(result.modelDiagnostic.rawOptionCount).toBe(1);
      expect(result.modelDiagnostic.rawOptions[0]).toMatchObject({ role: 'menuitem', primaryFamily: null,
        checkedAttribute: null, dataState: 'checked', recognizedContainers: [{ family: observedFamily, childElementCount: 2 }],
        selectedMarkers: [{ tag: 'svg', kind: 'selected_label' }] });
      expect(result.modelDiagnostic.rawFamilySummary).toEqual([{ role: 'menuitem', primaryFamily: null,
        recognizedFamily: observedFamily, visible: true, enabled: true, checkedAttribute: null, dataState: 'checked', selectedMarkerCount: 1 }]);
      expect(JSON.stringify(result.modelDiagnostic)).not.toContain('PRIVATE');
      const pending = f.run('selectModel', { modelChoice: choice(target) });
      if (provider === 'chatgpt') { for (let tick = 0; tick < 40; tick++) await Promise.resolve(); f.advanceTime(1_801); f.flush(); }
      expect(['model_unavailable', 'model_unverified']).toContain((await pending).error);
      expect(row.clicks).toBe(0);
    });

    test('a Selected icon and presentation data cannot prove a generic-header family choice', async () => {
      const { f, picker } = setup(false, { genericHeader: true });
      if (provider === 'chatgpt') picker.showFamily(); else picker.open();
      const rows = provider === 'chatgpt' ? picker.familyOptions : picker.options;
      for (const option of rows) delete option.values['aria-checked'];
      rows[0].values['data-state'] = 'checked'; rows[0].append(new Node('SVG', { 'aria-label': 'Selected' }));
      expect((await f.run('verifyModel', { expectedModelChoice: choice(initial) })).error).toBe('model_unverified');
      expect(rows.every((option: any) => option.clicks === 0)).toBe(true);
    });

    test('an already selected choice needs no selection mutation and a later drift is rejected', async () => {
      const { f, picker } = setup();
      expect(await f.run('selectModel', { modelChoice: choice(initial) })).toMatchObject({ selected: true });
      expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      if (provider !== 'chatgpt') expect(picker.trigger.clicks).toBe(0);
      picker.selected(target);
      expect(await f.run('selectModel', { modelChoice: choice(initial) })).toMatchObject({ error: 'model_mismatch' });
      expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
    });

    test('strict model drift blocks every editor action before selection mutation or insertion', async () => {
      const { f, picker } = setup();
      for (const action of ['prepare', 'insert', 'sendReady', 'submit', 'inspect', 'verifyModel']) {
        const result = await f.run(action, { expectedModelChoice: choice(target), prompt: 'PRIVATE PROMPT SENTINEL' });
        expect(result.error).toBe('model_mismatch');
        if (provider !== 'chatgpt') expect(result.modelEvidence.selected).toEqual(choice(initial));
        expect(result.text).toBeUndefined(); expect(JSON.stringify(result)).not.toContain('PRIVATE PROMPT SENTINEL');
      }
      if (provider !== 'chatgpt') expect(picker.trigger.clicks).toBe(0);
      expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      if (f.send) expect(f.send.clicks).toBe(0);
      expect(f.composer.textContent).toBe('');
    });

    test('missing, hidden, inert or message-authored picker cannot verify exact models', async () => {
      for (const change of [
        (f: any, p: any) => { p.trigger.connected = false; },
        (f: any, p: any) => { p.trigger.values.hidden = ''; },
        (f: any, p: any) => { p.trigger.values.inert = ''; },
        (f: any, p: any) => { p.trigger.values['aria-hidden'] = 'true'; },
        (f: any, p: any) => { f.body.children = f.body.children.filter((node: any) => node !== p.trigger); f.answer.append(p.trigger); },
      ]) {
        const { f, picker } = setup(true); change(f, picker);
        if (provider === 'chatgpt') f.window.webkit.messageHandlers.computaModelClock = { postMessage: () => {
          f.advanceTime(1_801); return Promise.resolve(true);
        } };
        const result = await f.run('inspect', { expectedModelChoice: choice(initial),
          ...(provider === 'chatgpt' ? { operationID: '2a56a1c2-7f3f-4ef4-9675-610a5b7cb1c8' } : {}) });
        expect(result).toMatchObject({ error: 'model_unverified' });
        expect(result.text).toBeUndefined(); expect(picker.trigger.clicks).toBe(0);
      }
    });

    test('duplicate visible pickers and conflicting checked model evidence fail closed', async () => {
      const first = setup(); installObservedModelPicker(first.f, provider, Node);
      expect(await first.f.run('inspect', { expectedModelChoice: choice(initial) })).toMatchObject({ error: 'model_unverified' });
      const { f, picker } = setup();
      if (provider === 'chatgpt') {
        picker.showFamily(); picker.familyOptions.forEach((option: any) => { option.values['aria-checked'] = 'true'; });
      } else {
        picker.open(); picker.options.forEach((option: any) => { option.values['aria-checked'] = option.children[0].text === target ? 'true' : 'false'; });
      }
      expect(await f.run('inspect', { expectedModelChoice: choice(initial) })).toMatchObject({ error: 'model_unverified' });
      expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      if (provider !== 'chatgpt') picker.options.forEach((option: any) => { option.values['aria-checked'] = 'true'; });
      expect((await f.run('verifyModel', { expectedModelChoice: choice(initial) })).error).toBe('model_unverified');
    });

    test('focus and presentation selection never substitute for the checked model radio', async () => {
      const { f, picker } = setup();
      if (provider === 'chatgpt') picker.showFamily(); else picker.open();
      const other = provider === 'chatgpt' ? picker.familyOptions[2]
        : picker.options.find((option: any) => option.children[0].text === target);
      other.values.class = 'selected focused'; other.values['data-state'] = 'checked'; other.values['aria-current'] = 'true';
      other.values['aria-selected'] = 'true';
      const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
      expect(result.modelEvidence.selected).toEqual(choice(initial));
      if (provider === 'chatgpt') expect(result.modelEvidence.chatSelection).toMatchObject({
        family: { key: 'GPT-6', label: 'GPT-6' }, power: { key: 'medium', label: 'Medium' } });
      expect(other.clicks).toBe(0);
    });

    if (provider !== 'chatgpt') test('lost primary and target-choice acknowledgments never replay any clicked stage', async () => {
      const primary = setup();
      primary.picker.trigger.onClick = () => { throw new Error('lost primary acknowledgment'); };
      await expect(primary.f.run('selectModel', { modelChoice: choice(target) })).rejects.toThrow('lost primary');
      for (let i = 0; i < 3; i++) expect(await primary.f.run('selectModel', { modelChoice: choice(target) })).toMatchObject({ pending: true });
      expect(primary.picker.trigger.clicks).toBe(1);
      const { f, picker } = setup(); picker.open();
      const selected = picker.options.find((option: any) => option.children[0].text === target);
      selected.onClick = () => { throw new Error('lost choice acknowledgment'); };
      await expect(f.run('selectModel', { modelChoice: choice(target) })).rejects.toThrow('lost choice');
      for (let i = 0; i < 3; i++) {
        const observing = f.run('selectModel', { modelChoice: choice(target) });
        if (provider === 'chatgpt') for (let tick = 0; tick < 8; tick++) { await Promise.resolve(); f.flush(); }
        const rejected = await observing;
        expect(provider === 'chatgpt' ? ['model_unverified', 'model_mismatch'] : ['model_mismatch']).toContain(rejected.error);
        expect(rejected.selected).toBeUndefined();
      }
      expect(selected.clicks).toBe(1);
      expect(picker.options.reduce((sum: number, option: any) => sum + option.clicks, 0)).toBe(1);
    });

    if (provider !== 'chatgpt') test('unavailable, disabled and duplicate exact choices are never clicked', async () => {
      for (const change of [
        (p: any) => { p.options.find((option: any) => option.children[0].text === target).disabled = true; },
        (p: any) => { p.options.find((option: any) => option.children[0].text === target).values['aria-disabled'] = 'true'; },
        (p: any) => { p.options.find((option: any) => option.children[0].text === target).append(new Node('SPAN', {}, 'Upgrade')); },
        (p: any) => { p.add(p.nested || p.menu, target); },
      ]) {
        const { f, picker } = setup(); picker.open(); change(picker);
        const result = await f.run('selectModel', { modelChoice: choice(target) });
        expect(['model_unavailable', 'model_unverified']).toContain(result.error);
        expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      }
    });

    test('unknown or malformed native choices cannot be coerced from label-only matches', async () => {
      for (const malformed of [null, { key: initial }, { key: initial, label: target }, { key: initial, label: initial, extra: true },
        { key: ' ' + initial, label: initial }, { key: initial, label: initial + ' ' }, { key: initial, label: '' },
        { key: 'x'.repeat(161), label: initial }]) {
        const { f, picker } = setup();
        const result = await advance(f, 'selectModel', { modelChoice: malformed });
        expect(['model_unverified', 'model_unavailable']).toContain(result.error);
        expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      }
    });

    test('unassociated menus provide structure diagnostics but never model choice authority', async () => {
      const { f, picker } = setup();
      delete picker.trigger.values['aria-controls']; delete picker.menu.values['aria-labelledby']; picker.open();
      const result = await f.run('discoverModels');
      expect(result.modelChoices).toBeUndefined();
      expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      const next = await f.run('discoverModels');
      expect(next).toMatchObject({ error: 'model_unverified' });
      const diagnostic = next.modelDiagnostic || result.modelDiagnostic;
      expect(diagnostic.unassociatedMenus.length).toBeGreaterThan(0);
      expect(diagnostic.unassociatedMenus.every((menu: any) => menu.primaryFamily === null)).toBe(true);
    });

    test('response prose cannot grant attribution and inspections make no selection mutations', async () => {
      const { f, picker } = setup(true);
      f.answer.append(new Node('SPAN', {}, 'I am ' + target));
      for (let i = 0; i < 3; i++) {
        const result = await f.run('inspect', { expectedModelChoice: choice(initial) });
        expect(result.modelEvidence).toMatchObject({ selected: choice(initial), verification: 'website_selection' });
        expect(result.modelEvidence.response).toBeUndefined();
        expect(result.modelEvidence.source).toBe(provider === 'chatgpt' ? 'selected_model_indicator' : 'model_picker_label');
      }
      if (provider !== 'chatgpt') expect(picker.trigger.clicks).toBe(0);
      expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
    });

    test('a digest yield cannot admit a response after the website model changed', async () => {
      const { f, picker } = setup(true);
      f.onDigest(() => picker.selected(target));
      expect(await f.run('inspect', { expectedModelChoice: choice(initial) })).toMatchObject({ error: 'model_mismatch' });
      if (provider !== 'chatgpt') expect(picker.trigger.clicks).toBe(0);
      expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
    });

    test('the final concrete verification must observe current temporary mode after its picker await', async () => {
      const { f, picker } = setup(false, { genericHeader: true, unmountMenus: true });
      const click = picker.trigger.onClick; let opens = 0;
      picker.trigger.onClick = () => {
        const opening = picker.menu.values.hidden !== undefined; click();
        if (opening && ++opens === modelOnlyOpens) {
          if (provider === 'chatgpt') f.temporary.connected = false;
          else { f.badge.connected = false; f.exit.connected = false; }
        }
      };
      const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
      expect(result.error).toBe('temporary_mode_unverified'); expect(result.modelEvidence).toBeUndefined();
      expect(opens).toBe(modelOnlyOpens); expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      expect(f.composer.textContent).toBe(''); if (f.send) expect(f.send.clicks).toBe(0);
    });

    test('final concrete verification accepts mode controls hidden only by the associated open modal', async () => {
      const { f, picker } = setup(false, { genericHeader: true, unmountMenus: true });
      const modes = provider === 'chatgpt' ? [f.temporary] : [f.header, f.exit];
      const background = new Node('DIV'); f.body.children = f.body.children.filter((node: any) => !modes.includes(node));
      background.append(...modes); f.body.append(background);
      const click = picker.trigger.onClick; let opens = 0;
      picker.trigger.onClick = () => {
        const opening = picker.menu.values.hidden !== undefined; click();
        if (opening) { opens++; background.values['aria-hidden'] = 'true'; }
        else delete background.values['aria-hidden'];
      };
      if (provider === 'chatgpt' || provider === 'claude') {
        for (const menu of [picker.menu, picker.nested].filter(Boolean)) {
          const escape = menu.onDispatch;
          menu.onDispatch = (event: any) => { escape(event); delete background.values['aria-hidden']; };
        }
      }
      const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
      expect(result.error).toBeUndefined(); expect(result.modelEvidence.selected).toEqual(choice(initial));
      expect(opens).toBe(modelOnlyOpens); expect(background.values['aria-hidden']).toBeUndefined();
      expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      if (f.send) expect(f.send.clicks).toBe(0);
    });

    test('first acknowledged bubbles during each fresh model read discard only the read observation', async () => {
      for (const action of ['inspect', 'verifyModel']) for (const appendOnOpen of proofOpenings(action)) {
        const { f, picker } = setup(false, { genericHeader: true });
        const prompt = 'Synthetic pending first\n\n' + markerLine;
        Object.assign(f.world, { __computaModelFirstSubmitted: true, __computaModelFirstMarker: firstMarker,
          __computaModelFirstPrompt: prompt, __computaModelLastSubmissionCount: 0 });
        const click = picker.trigger.onClick; let opens = 0, appended = false;
        picker.trigger.onClick = () => {
          const opening = picker.menu.values.hidden !== undefined; click();
          if (opening && ++opens === appendOnOpen) { appended = true; f.appendUser(prompt); }
        };
        const discarded = await f.run(action, { expectedUserCounts: [0, 1], expectedModelChoice: choice(initial) });
        expect(discarded).toEqual({ error: 'acknowledged_user_append', detail: 'readonly_model_observation' });
        expect(appended).toBe(true); expect(f.world.__computaModelFirstProof).toBeUndefined();
        expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
        expect((await f.run('inspect', { expectedUserCounts: [0, 1], expectedModelChoice: choice(initial) })).firstUserVerified).toBe(true);
        if (f.send) expect(f.send.clicks).toBe(0);
      }
    });

    test('acknowledged continuation bubbles during each model read retain exact first-message pins', async () => {
      for (const action of ['inspect', 'verifyModel']) for (const appendOnOpen of proofOpenings(action)) {
        const { f, picker } = setup(true, { genericHeader: true });
        const first = await f.run('inspect', { expectedUserCounts: [1], expectedModelChoice: choice(initial) });
        const pin = f.world.__computaModelFirstProof;
        f.world.__computaModelLastSubmissionCount = 1;
        const click = picker.trigger.onClick; let opens = 0;
        picker.trigger.onClick = () => {
          const opening = picker.menu.values.hidden !== undefined; click();
          if (opening && ++opens === appendOnOpen) f.appendUser('Synthetic acknowledged continuation');
        };
        expect(await f.run(action, { expectedUserCounts: [1, 2], expectedModelChoice: choice(initial) }))
          .toEqual({ error: 'acknowledged_user_append', detail: 'readonly_model_observation' });
        expect(f.world.__computaModelFirstProof).toBe(pin);
        const fresh = await f.run('inspect', { expectedUserCounts: [1, 2], expectedModelChoice: choice(initial) });
        expect(fresh.firstUserFingerprint).toBe(first.firstUserFingerprint); expect(fresh.firstUserVerified).toBe(true);
        if (f.send) expect(f.send.clicks).toBe(0);
      }
    });

    test('digest-time acknowledged appends keep the same exact model-read constraints', async () => {
      for (const foreignMarker of [false, true]) {
        const { f } = setup(true);
        await f.run('inspect', { expectedUserCounts: [1], expectedModelChoice: choice(initial) });
        f.world.__computaModelLastSubmissionCount = 1;
        f.onDigest(() => {
          f.appendUser('Synthetic digest continuation');
          if (foreignMarker) f.world.__computaModelFirstMarker = '00000000-0000-0000-0000-000000000000';
        });
        const result = await f.run('inspect', { expectedUserCounts: [1, 2], expectedModelChoice: choice(initial) });
        if (foreignMarker) expect(result.error).toBe('conversation_changed');
        else expect(result).toEqual({ error: 'acknowledged_user_append', detail: 'readonly_model_observation' });
      }
    });

    test('an exact disconnected first-root replacement during each model read is discarded for a fresh pinned inspect', async () => {
      for (const action of ['inspect', 'verifyModel']) for (const replaceOnOpen of proofOpenings(action)) {
        const { f, picker } = setup(true, { genericHeader: true });
        const first = await f.run('inspect', { expectedUserCounts: [1], expectedModelChoice: choice(initial) });
        const originalRoot = firstRoot(f), originalBody = f.userBody, pin = f.world.__computaModelFirstProof;
        const click = picker.trigger.onClick; let opens = 0;
        picker.trigger.onClick = () => {
          const opening = picker.menu.values.hidden !== undefined; click();
          if (opening && ++opens === replaceOnOpen) replaceFirstRoot(f, originalRoot, originalBody);
        };
        expect(await f.run(action, { expectedUserCounts: [1], expectedModelChoice: choice(initial) }))
          .toEqual({ error: 'first_user_observation_replaced', detail: 'readonly_model_observation' });
        expect(originalRoot.isConnected).toBe(false); expect(originalBody.isConnected).toBe(false);
        expect(f.world.__computaModelFirstProof).toBe(pin);
        const fresh = await f.run('inspect', { expectedUserCounts: [1], expectedModelChoice: choice(initial) });
        expect(fresh.firstUserVerified).toBe(true); expect(fresh.firstUserFingerprint).toBe(first.firstUserFingerprint);
        if (f.send) expect(f.send.clicks).toBe(0);
      }
    });

    test('replacement retry requires disconnected exact scoped bytes, marker, count, owner, pins and temporary state', async () => {
      for (const change of [
        (f: any, oldRoot: any, pair: any) => { pair.body.text += ' Changed payload'; },
        (f: any, oldRoot: any, pair: any) => { pair.body.text = pair.body.text.replace(firstMarker, '00000000-0000-0000-0000-000000000000'); },
        (f: any) => { f.world.__computaModelFirstProof.fingerprint = '0'.repeat(64); },
        (f: any) => { f.world.__computaModelFirstMarker = '00000000-0000-0000-0000-000000000000'; },
        (f: any) => { f.world.__computaModelOwner = 'foreign'; },
        (f: any) => { f.document.URL += '&changed=1'; },
        (f: any) => { if (provider === 'chatgpt') f.temporary.connected = false; else f.temporary(false); },
        (f: any) => { f.appendUser('Unexpected count append'); },
        (f: any, oldRoot: any) => { oldRoot.connected = true; oldRoot.values = {}; oldRoot.tagName = 'SECTION'; f.body.append(oldRoot); },
        ...(provider === 'claude' ? [(f: any, oldRoot: any, pair: any) => { pair.parent.values.id = 'different-provider-identity'; }] : []),
      ]) {
        const { f, picker } = setup(true, { genericHeader: true });
        await f.run('inspect', { expectedUserCounts: [1], expectedModelChoice: choice(initial) });
        const root = firstRoot(f), body = f.userBody, click = picker.trigger.onClick; let replaced = false;
        picker.trigger.onClick = () => {
          const opening = picker.menu.values.hidden !== undefined; click();
          if (opening && !replaced) { replaced = true; const pair = replaceFirstRoot(f, root, body); change(f, root, pair); }
        };
        const result = await f.run('inspect', { expectedUserCounts: [1], expectedModelChoice: choice(initial) });
        expect(result.error).toBeDefined(); expect(result.error).not.toBe('first_user_observation_replaced');
        expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
        if (f.send) expect(f.send.clicks).toBe(0);
      }
    });

    test('a second replacement during replacement SHA is rejected and every editor action remains strict', async () => {
      for (const action of ['inspect', 'prepare', 'insert', 'sendReady', 'submit']) {
        const { f, picker } = setup(true, { genericHeader: true });
        await f.run('inspect', { expectedUserCounts: [1], expectedModelChoice: choice(initial) });
        const root = firstRoot(f), body = f.userBody, click = picker.trigger.onClick; let replaced = false;
        picker.trigger.onClick = () => {
          const opening = picker.menu.values.hidden !== undefined; click();
          if (opening && !replaced) {
            replaced = true; const pair = replaceFirstRoot(f, root, body);
            if (action === 'inspect') f.onDigest(() => replaceFirstRoot(f, pair.root, pair.body));
          }
        };
        const result = await f.run(action, { expectedUserCounts: [1], expectedModelChoice: choice(initial), prompt: 'PRIVATE INSERT' });
        expect(result.error).toBe('conversation_changed'); expect(result.error).not.toBe('first_user_observation_replaced');
        expect(f.composer.textContent).toBe(''); if (f.send) expect(f.send.clicks).toBe(0);
      }
    });

    test('changed bodies, foreign markers, unexpected counts and unclaimed appends never get read retry authority', async () => {
      for (const change of [
        (f: any, body: any) => { body.text += ' Changed first body'; },
        (f: any) => { f.world.__computaModelFirstMarker = '00000000-0000-0000-0000-000000000000'; },
        (f: any) => { delete f.world.__computaModelLastSubmissionCount; },
        (f: any) => { f.appendUser('Unexpected second append'); },
        (f: any) => { f.world.__computaModelOwner = 'foreign'; },
      ]) {
        const { f, picker } = setup(true, { genericHeader: true });
        await f.run('inspect', { expectedUserCounts: [1], expectedModelChoice: choice(initial) });
        const body = f.userBody; f.world.__computaModelLastSubmissionCount = 1;
        const click = picker.trigger.onClick; let appended = false;
        picker.trigger.onClick = () => {
          const opening = picker.menu.values.hidden !== undefined; click();
          if (opening && !appended) { appended = true; f.appendUser('Synthetic continuation'); change(f, body); }
        };
        const rejected = await f.run('inspect', { expectedUserCounts: [1, 2], expectedModelChoice: choice(initial) });
        expect(rejected.error).not.toBe('acknowledged_user_append'); expect(rejected.error).toBeDefined();
        expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
        if (f.send) expect(f.send.clicks).toBe(0);
      }
    });

    test('acknowledged appends during model reads never authorize an editor mutation', async () => {
      for (const action of ['prepare', 'insert', 'sendReady', 'submit']) {
        const { f, picker } = setup(true, { genericHeader: true });
        await f.run('inspect', { expectedUserCounts: [1], expectedModelChoice: choice(initial) });
        f.world.__computaModelLastSubmissionCount = 1;
        const click = picker.trigger.onClick; let appended = false;
        picker.trigger.onClick = () => {
          const opening = picker.menu.values.hidden !== undefined; click();
          if (opening && !appended) { appended = true; f.appendUser('Synthetic continuation'); }
        };
        const rejected = await f.run(action, { expectedUserCounts: [1, 2], expectedModelChoice: choice(initial), prompt: 'PRIVATE INSERT SENTINEL' });
        expect(rejected.error).toBe('conversation_changed'); expect(rejected.error).not.toBe('acknowledged_user_append');
        expect(f.composer.textContent).toBe('');
        if (f.send) expect(f.send.clicks).toBe(0);
      }
    });

    if (provider === 'chatgpt') describe('owned collapsed first message expansion', () => {
      const expansionInput = { allowFirstUserExpansion: true, firstUserExpansionModelChoice: choice(initial) };
      const collapsed = async (behavior: { genericHeader?: boolean } = {}) => {
        const { f, picker } = setup(true, behavior);
        // Establish real Chat/temporary provenance without binding the staged
        // first message; the native first-submission permission stays explicit.
        expect((await f.run('inspect', { allowFirstUserBinding: false })).error).toBe('conversation_changed');
        const prompt = 'PRIVATE LONG OUTBOUND\n' + 'x'.repeat(40_000) + '\n\n' + markerLine;
        f.world.__computaModelFirstPrompt = prompt; f.world.__computaModelLastSubmissionCount = 0;
        f.userBody.text = prompt.slice(0, 10_240);
        const root = firstRoot(f), expand = new Node('BUTTON', { 'aria-label': 'Show more' });
        const send = new Node('BUTTON', { 'aria-label': 'Send' }); root.append(expand); f.body.append(send);
        return { f, picker, root, expand, send, prompt };
      };
      const notify = (f: any) => f.observers.forEach((observer: any) => observer.callback([
        { type: 'characterData', target: { nodeType: 3, parentElement: f.userBody } },
      ]));
      const noSend = (f: any, picker: any, send: any) => {
        expect(send.clicks).toBe(0); expect(f.composer.textContent).toBe(''); expect(f.composer.events).toHaveLength(0);
        expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      };
      const rejected = (result: any) => {
        expect(result).toMatchObject({ error: 'conversation_changed', detail: 'first_user_message' });
        expect(result.debugStructure).not.toContain('PRIVATE'); expect(result.debugStructure).not.toContain(firstMarker);
      };
      test('a recovery-only inspect suppresses a fresh first-message expansion claim without changing ordinary inspection', async () => {
        for (const suppress of [true, false, undefined]) {
          const { f, picker, expand, send, prompt } = await collapsed();
          expand.onClick = () => { f.userBody.text = prompt; };
          const result = await f.run('inspect', { ...expansionInput, suppressFirstUserExpansionClaim: suppress });
          if (suppress === true) {
            rejected(result); expect(expand.clicks).toBe(0);
            expect(f.world.__computaModelFirstExpansion).toBeUndefined();
            expect(f.world.__computaModelFirstProof).toBeUndefined();
            expect(f.userBody.text).toBe(prompt.slice(0, 10_240));
          } else {
            expect(result.firstUserVerified).toBe(true); expect(expand.clicks).toBe(1);
            expect(f.world.__computaModelFirstExpansion.outcome).toBe('expanded');
          }
          noSend(f, picker, send);
        }
      });

      test('a suppressed recovery can bind a prior completed exact expansion without a new claim or click', async () => {
        const { f, picker, expand, send, prompt } = await collapsed();
        expand.onClick = () => { f.userBody.text = prompt; };
        const first = await f.run('inspect', { ...expansionInput, expectedModelChoice: choice(target) });
        expect(first.error).toBe('model_mismatch'); expect(f.world.__computaModelFirstProof).toBeUndefined();
        const candidate = f.world.__computaModelFirstExpansion, deadline = candidate.deadline;
        expect(candidate).toMatchObject({ outcome: 'expanded', expandedText: prompt, clicked: true });
        const result = await f.run('inspect', { ...expansionInput, suppressFirstUserExpansionClaim: true,
          expectedModelChoice: choice(initial) });
        expect(result.firstUserVerified).toBe(true); expect(result.firstUserMarkerVerified).toBe(true);
        expect(f.world.__computaModelFirstExpansion).toBe(candidate);
        expect(candidate.deadline).toBe(deadline); expect(candidate.expandedText).toBe(prompt);
        expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('suppressed recovery preserves failed timed-out and still-pending expansion claims without binding or cleanup authority', async () => {
        for (const state of ['failed', 'timeout', 'pending']) {
          const { f, picker, expand, send, prompt } = await collapsed();
          let dispatched!: () => void; const click = new Promise<void>(resolve => { dispatched = resolve; });
          expand.onClick = () => { dispatched(); if (state === 'failed') throw new Error('PRIVATE FAILED EXPANSION'); };
          const pending = f.run('inspect', expansionInput); await click;
          if (state === 'timeout') f.flush();
          if (state !== 'pending') { rejected(await pending); f.userBody.text = prompt; }
          const candidate = f.world.__computaModelFirstExpansion, deadline = candidate.deadline;
          const outcome = state === 'pending' ? 'claimed' : state;
          expect(candidate.outcome).toBe(outcome);
          for (const action of ['inspect', 'cleanup']) {
            const result = await f.run(action, { ...expansionInput, suppressFirstUserExpansionClaim: true });
            rejected(result); expect(f.world.__computaModelFirstProof).toBeUndefined();
            expect(f.world.__computaModelFirstExpansion).toBe(candidate);
            expect(candidate.outcome).toBe(outcome); expect(candidate.deadline).toBe(deadline);
            expect(expand.clicks).toBe(1); noSend(f, picker, send);
          }
          if (state === 'pending') {
            // The recovery read has no mutation authority; the original bounded
            // observation can still receive its own completion event.
            f.userBody.text = prompt; notify(f);
            expect((await pending).firstUserVerified).toBe(true);
            expect(expand.clicks).toBe(1); noSend(f, picker, send);
          }
        }
      });

      const rejectedFramedExpansion = async (expectedJSON: string, renderedJSON: string, frame = 'unique',
        decorate?: (f: any, prompt: string, rendered: string) => void) => {
        const { f, picker, expand, send } = await collapsed();
        const prefix = 'PRIVATE FRAME PREFIX\n' + 'x'.repeat(11_000) + '\nCOMPLETE_RESPONSES_REQUEST_JSON:\n';
        const suffix = '\nEND_COMPLETE_RESPONSES_REQUEST_JSON.\n\n' + markerLine;
        const prompt = prefix + expectedJSON + suffix;
        f.world.__computaModelFirstPrompt = prompt; f.userBody.text = prompt.slice(0, 10_240);
        expand.onClick = () => {
          const rendered = prefix + renderedJSON + suffix;
          f.userBody.text = frame === 'missing' ? rendered.replace('COMPLETE_RESPONSES_REQUEST_JSON:\n', '')
            : frame === 'duplicate' ? rendered + '\nEND_COMPLETE_RESPONSES_REQUEST_JSON.' : rendered;
          decorate?.(f, prompt, f.userBody.text);
        };
        const result = await f.run('inspect', expansionInput);
        rejected(result); expect(expand.clicks).toBe(1); noSend(f, picker, send);
        expect(f.world.__computaModelFirstProof).toBeUndefined();
        expect(result.debugStructure).not.toContain('private_key');
        expect(result.debugStructure).not.toContain('private_value');
        return JSON.parse(result.debugStructure);
      };

      test('framed payload diagnostics classify exact parsed differences without retaining keys or changing rejection', async () => {
        const cases = [
          ['{"tools":[]}', '{"tools":{}}', 'tools', 'container_type', 'array', 'object'],
          ['{"input":["private_value_a","private_value_b"]}', '{"input":["private_value_b","private_value_a"]}', 'input', 'leaf_value', 'string', 'string'],
          ['{"instructions":"private_value_a"}', '{"instructions":"private_value_b"}', 'instructions', 'leaf_value', 'string', 'string'],
          ['{"metadata":{"private_key":"private_value_a"}}', '{"metadata":{"private_key":"private_value_b"}}', 'metadata', 'leaf_value', 'string', 'string'],
          ['{"private_key":"private_value_a"}', '{"private_key":"private_value_b"}', 'other', 'leaf_value', 'string', 'string'],
          ['{"input":[]}', '{}', 'input', 'object_keys', 'array', 'missing'],
          ['{"tools":[1]}', '{"tools":[]}', 'tools', 'array_length', 'array', 'array'],
          ['{"input":null}', '{"input":true}', 'input', 'leaf_type', 'null', 'boolean'],
        ];
        for (const [expected, rendered, field, kind, expectedType, renderedType] of cases) {
          expect(await rejectedFramedExpansion(expected, rendered)).toMatchObject({
            payloadExpectedFrameUnique: true, payloadRenderedFrameUnique: true,
            payloadExpectedParsed: true, payloadRenderedParsed: true, payloadOutsideFrameMatches: true,
            payloadCompared: true, payloadParsedJSONEqual: false, payloadUnavailableReason: 'none',
            payloadMismatchField: field, payloadMismatchKind: kind,
            payloadExpectedType: expectedType, payloadRenderedType: renderedType,
          });
        }
      });

      test('parsed equality from object reordering or duplicate keys never authorizes an altered expanded prompt', async () => {
        for (const [expected, rendered, reordered] of [
          ['{"tools":[],"input":[],"metadata":{"private_key":"private_value"}}', '{"metadata":{"private_key":"private_value"},"input":[],"tools":[]}', true],
          ['{"instructions":"private_value"}', '{"instructions":"different","instructions":"private_value"}', false],
        ] as const) {
          expect(await rejectedFramedExpansion(expected, rendered)).toMatchObject({
            expansionASCIIPromptMatches: false, payloadCompared: true, payloadParsedJSONEqual: true,
            payloadOutsideFrameMatches: true, payloadObjectKeyOrderChanged: reordered, payloadUnavailableReason: 'none',
            payloadMismatchField: 'none', payloadMismatchKind: 'none', payloadExpectedType: 'none', payloadRenderedType: 'none',
          });
        }
      });

      test('framed payload diagnostics stop within finite frame parse depth node and numeric budgets', async () => {
        const nested = '['.repeat(70) + '0' + ']'.repeat(70);
        const many = '[' + Array(8_200).fill('0').join(',') + ']';
        for (const [rendered, frame, reason, renderedFrame, renderedParsed] of [
          ['{', 'unique', 'parse_failure', true, false],
          ['{"tools":{}}', 'missing', 'missing_frame', false, false],
          ['{"tools":{}}', 'duplicate', 'missing_frame', false, false],
          ['{"tools":' + nested + '}', 'unique', 'bounds', true, true],
          ['{"tools":' + many + '}', 'unique', 'bounds', true, true],
          ['{"tools":9007199254740993}', 'unique', 'number_precision', true, true],
          ['{"tools":1e309}', 'unique', 'number_precision', true, true],
          ['{"tools":"' + 'x'.repeat(181_000) + '"}', 'unique', 'bounds', false, false],
        ] as const) {
          expect(await rejectedFramedExpansion('{"tools":[]}', rendered, frame)).toMatchObject({
            payloadRenderedFrameUnique: renderedFrame, payloadRenderedParsed: renderedParsed,
            payloadCompared: false, payloadParsedJSONEqual: false, payloadObjectKeyOrderChanged: false,
            payloadUnavailableReason: reason, payloadMismatchField: 'none', payloadMismatchKind: 'none',
            payloadExpectedType: 'none', payloadRenderedType: 'none',
          });
        }
      });

      const literalText = (data: any) => ({ nodeType: 3, data });
      const literalElement = (tag: string, children: any[], values: Record<string, string> = {}) => {
        const element = new Node(tag, values);
        element.children = children.filter(child => child.nodeType === 1);
        for (const child of children) child.parentElement = element;
        Object.defineProperty(element, 'childNodes', { get: () => children });
        Object.defineProperty(element, 'textContent', { get: () => children.map(child => child.nodeType === 3
          ? typeof child.data === 'string' ? child.data : '' : child.textContent).join('') });
        return element;
      };
      const publishLiteralDOM = (f: any, rendered: string, children: any[]) => {
        for (const child of children) child.parentElement = f.userBody;
        f.userBody.children = children.filter(child => child.nodeType === 1);
        Object.defineProperty(f.userBody, 'innerText', { get: () => rendered });
        Object.defineProperty(f.userBody, 'textContent', { get: () => children.map(child => child.nodeType === 3
          ? typeof child.data === 'string' ? child.data : '' : child.textContent).join('') });
        Object.defineProperty(f.userBody, 'childNodes', { get: () => children });
      };

      test('literal DOM text BR and paragraph comparisons remain diagnostic when the rendered first body is invalid', async () => {
        for (const kind of ['text', 'br', 'paragraph']) {
          const diagnostic = await rejectedFramedExpansion('{"tools":[]}', '{"tools":{]}', 'unique', (f, prompt, rendered) => {
            const lines = prompt.split('\n');
            const children = kind === 'text' ? [literalText(prompt)] : kind === 'paragraph'
              ? lines.map(line => literalElement('P', [literalText(line)]))
              : lines.flatMap((line, index) => index ? [literalElement('BR', []), literalText(line)] : [literalText(line)]);
            publishLiteralDOM(f, rendered, children);
          });
          expect(diagnostic).toMatchObject({ payloadRenderedParsed: false, literalDOMAvailable: true,
            literalDOMMatchesPrompt: true, literalDOMMatchesRendered: false, literalDOMUnavailableReason: 'none',
            literalDOMFrameUnique: true, literalDOMFrameParsed: true, literalDOMPayloadCompared: true,
            literalDOMParsedJSONEqual: true, literalDOMPayloadUnavailableReason: 'none' });
          expect(diagnostic.literalDOMParagraphCount > 0).toBe(kind === 'paragraph');
          expect(diagnostic.literalDOMBRCount > 0).toBe(kind === 'br');
        }
      });

      test('hidden inert interactive or unsupported literal markup cannot claim a matching source stream', async () => {
        for (const [tag, values, reason] of [
          ['SPAN', { 'aria-hidden': 'true' }, 'hidden_markup'], ['SPAN', { inert: '' }, 'inert_markup'],
          ['BUTTON', {}, 'control_markup'], ['CODE', {}, 'unsupported_markup'], ['DIV', {}, 'unsupported_markup'],
        ] as [string, Record<string, string>, string][]) {
          const diagnostic = await rejectedFramedExpansion('{"tools":[]}', '{"tools":{]}', 'unique', (f, prompt, rendered) => {
            // One sole immediate DIV is now diagnostic-only scaffolding. A
            // second nested DIV must still be rejected without skipping it.
            const children = tag === 'DIV' ? [literalElement('DIV', [literalText(prompt)])] : [literalText(prompt)];
            publishLiteralDOM(f, rendered, [literalElement(tag, children, values)]);
          });
          expect(diagnostic).toMatchObject({ literalDOMAvailable: false, literalDOMMatchesPrompt: false,
            literalDOMMatchesRendered: false, literalDOMUnavailableReason: reason, literalDOMFrameUnique: false,
            literalDOMFrameParsed: false, literalDOMPayloadCompared: false, literalDOMParsedJSONEqual: false,
            literalDOMPayloadUnavailableReason: 'unavailable' });
        }
      });

      test('literal DOM diagnostics retain altered nested text and stop at exact node depth character and read budgets', async () => {
        for (const kind of ['changed', 'nodes', 'depth', 'characters', 'read']) {
          const diagnostic = await rejectedFramedExpansion('{"tools":[]}', '{"tools":{]}', 'unique', (f, prompt, rendered) => {
            let children: any[];
            if (kind === 'changed') children = [literalElement('SPAN', [literalText(prompt.replace('{"tools":[]}', '{"tools":{}}'))])];
            else if (kind === 'nodes') children = Array.from({ length: 8_200 }, () => literalText(''));
            else if (kind === 'depth') {
              let nested = literalElement('SPAN', [literalText(prompt)]);
              for (let i = 0; i < 66; i++) nested = literalElement('SPAN', [nested]);
              children = [nested];
            } else if (kind === 'characters') children = [literalText('x'.repeat(180_201))];
            else children = [literalText(123)];
            publishLiteralDOM(f, rendered, children);
          });
          if (kind === 'changed') expect(diagnostic).toMatchObject({ literalDOMAvailable: true, literalDOMMatchesPrompt: false,
            literalDOMMatchesRendered: false, literalDOMFrameParsed: true, literalDOMPayloadCompared: true,
            literalDOMParsedJSONEqual: false, literalDOMUnavailableReason: 'none' });
          else {
            expect(diagnostic).toMatchObject({ literalDOMAvailable: false, literalDOMMatchesPrompt: false,
              literalDOMMatchesRendered: false, literalDOMUnavailableReason: kind === 'nodes' ? 'node_budget'
                : kind === 'depth' ? 'depth_budget' : kind === 'characters' ? 'character_budget' : 'read_failure',
              literalDOMPayloadUnavailableReason: 'unavailable' });
            if (kind === 'nodes') expect(diagnostic.literalDOMNodeCount).toBe(8_193);
            if (kind === 'depth') expect(diagnostic.literalDOMMaxDepth).toBe(65);
            if (kind === 'characters') expect(diagnostic.literalDOMLength).toBe(180_201);
          }
        }
      });

      test('one delayed expansion waits for an event and binds only the complete exact first body', async () => {
        const { f, picker, expand, send, prompt } = await collapsed();
        let dispatched!: () => void; const click = new Promise<void>(resolve => { dispatched = resolve; });
        expand.onClick = () => { expect(f.world.__computaModelFirstExpansion.clicked).toBe(true); dispatched(); };
        let settled = false;
        const pending = f.run('inspect', expansionInput).then((result: any) => { settled = true; return result; });
        await click; await Promise.resolve();
        expect(settled).toBe(false); expect(f.world.__computaModelFirstProof).toBeUndefined();
        expect(f.scheduledDelays.filter((delay: number) => delay > 1_000)).toHaveLength(1);
        rejected(await f.run('inspect', expansionInput)); expect(expand.clicks).toBe(1);
        f.userBody.text = prompt.slice(0, 20_000); notify(f); await Promise.resolve();
        expect(settled).toBe(false); expect(f.world.__computaModelFirstProof).toBeUndefined();
        f.userBody.text = prompt; notify(f);
        const result = await pending;
        expect(result.firstUserVerified).toBe(true); expect(result.firstUserMarkerVerified).toBe(true);
        expect(result.firstUserFingerprint).toMatch(/^[a-f0-9]{64}$/);
        expect(expand.clicks).toBe(1); expect(result.firstUserDebugStructure).not.toContain('PRIVATE');
        expect(JSON.parse(result.firstUserDebugStructure).expansionOutcome).toBe('expanded');
        expect(result.firstUserDebugStructure).not.toContain(firstMarker); noSend(f, picker, send);
        expect((await f.run('inspect', expansionInput)).firstUserVerified).toBe(true); expect(expand.clicks).toBe(1);
      });

      const productRecords = (f: any, records: any[]) => {
        for (const observer of [...f.observers]) observer.callback(records);
      };
      const messageChurn = (f: any, count: number) => Array.from({ length: count }, (_, index) => index % 3 === 0
        ? { type: 'characterData', target: { nodeType: 3, parentElement: f.userBody } }
        : index % 3 === 1 ? { type: 'attributes', target: f.userBody, attributeName: 'class', oldValue: 'PRIVATE OLD CLASS' }
          : { type: 'childList', target: f.userBody, addedNodes: [new Node('SPAN', {}, 'PRIVATE RENDER FRAGMENT')], removedNodes: [] });
      const composerChurn = (f: any, count: number) => Array.from({ length: count }, (_, index) => ({
        type: 'attributes', target: f.composer, attributeName: index % 2 ? 'style' : 'class', oldValue: 'PRIVATE PRESENTATION' }));
      const structuralChurn = (f: any, count: number) => {
        const holder = new Node('DIV'); f.body.append(holder);
        return Array.from({ length: count }, () => {
          const node = new Node('SPAN', {}, 'render'); holder.append(node);
          return { type: 'childList', target: holder, addedNodes: [node], removedNodes: [] };
        });
      };

      test('bounded product analysis completes a full 600-record structural render batch', async () => {
        const { f, picker, expand, send, prompt } = await collapsed();
        expand.onClick = () => { f.userBody.text = prompt; productRecords(f, structuralChurn(f, 600)); };
        const result = await f.run('inspect', expansionInput);
        expect(result.firstUserVerified).toBe(true); expect(f.world.__computaChatProductMode.invalidated).toBe(false);
        noSend(f, picker, send);
      });

      test('complete structural analysis keeps late Work, moved controls and historical relabels negative', async () => {
        for (const kind of ['tracked', 'new_detached', 'late_descendant', 'moved_group', 'new_moved_group', 'new_wrapped_moved_group', 'group_label', 'control_label', 'control_role', 'control_text', 'label_id']) {
          const { f, picker, root, expand, send, prompt } = await collapsed();
          expand.onClick = () => {
            f.userBody.text = prompt; const records: any[] = structuralChurn(f, 600);
            if (kind === 'tracked') records.push({ type: 'attributes', target: f.workMode, attributeName: 'aria-pressed', oldValue: 'true' });
            if (kind === 'new_detached' || kind === 'late_descendant' || kind === 'control_label') {
              const work = new Node('BUTTON', { 'aria-pressed': 'false', ...(kind === 'control_label' ? { 'aria-label': 'Other' } : {}) }, 'Work');
              const added = kind === 'late_descendant' ? new Node('DIV') : work;
              if (kind === 'late_descendant') { added.append(...Array.from({ length: 130 }, () => new Node('SPAN'))); added.append(work); }
              records.push({ type: 'childList', target: f.modeGroup, addedNodes: [added], removedNodes: [] },
                { type: 'attributes', target: work, attributeName: kind === 'control_label' ? 'aria-label' : 'aria-pressed',
                  oldValue: kind === 'control_label' ? 'Work' : 'true' },
                { type: 'childList', target: f.modeGroup, addedNodes: [], removedNodes: [added] });
            }
            if (kind === 'moved_group') {
              f.body.children = f.body.children.filter((node: any) => node !== f.modeGroup); root.append(f.modeGroup);
              records.push({ type: 'childList', target: f.body, addedNodes: [], removedNodes: [f.modeGroup] },
                { type: 'childList', target: root, addedNodes: [f.modeGroup], removedNodes: [] },
                { type: 'attributes', target: f.workMode, attributeName: 'aria-pressed', oldValue: 'true' });
            }
            if (kind === 'group_label') {
              const group = new Node('DIV', { 'aria-label': 'Other' });
              const work = new Node('BUTTON', { 'aria-pressed': 'false' }, 'Work'); group.append(work); f.body.append(group);
              records.push({ type: 'childList', target: f.body, addedNodes: [group], removedNodes: [] },
                { type: 'attributes', target: group, attributeName: 'aria-label', oldValue: 'Composer mode' },
                { type: 'attributes', target: work, attributeName: 'aria-pressed', oldValue: 'true' });
            }
            if (kind === 'new_moved_group' || kind === 'new_wrapped_moved_group') {
              const group = new Node('DIV', { 'aria-label': 'Composer mode' });
              const work = new Node('BUTTON', { 'aria-pressed': 'false' }, 'Work'); group.append(work);
              const mounted = kind === 'new_wrapped_moved_group' ? new Node('DIV') : group;
              if (mounted !== group) mounted.append(group); root.append(mounted);
              records.push({ type: 'childList', target: f.body, addedNodes: [mounted], removedNodes: [] },
                { type: 'attributes', target: work, attributeName: 'aria-pressed', oldValue: 'true' },
                { type: 'childList', target: f.body, addedNodes: [], removedNodes: [mounted] },
                { type: 'childList', target: root, addedNodes: [mounted], removedNodes: [] });
            }
            if (kind === 'control_text') records.push({ type: 'characterData', target: { nodeType: 3, parentElement: f.chatMode }, oldValue: 'Work' });
            if (kind === 'control_role') {
              const work = new Node('DIV', { role: 'group', 'aria-label': 'Work', 'aria-pressed': 'false' });
              records.push({ type: 'childList', target: f.modeGroup, addedNodes: [work], removedNodes: [] },
                { type: 'attributes', target: work, attributeName: 'role', oldValue: 'button' },
                { type: 'attributes', target: work, attributeName: 'aria-pressed', oldValue: 'true' },
                { type: 'childList', target: f.modeGroup, addedNodes: [], removedNodes: [work] });
            }
            if (kind === 'label_id') {
              const label = new Node('SPAN', { id: 'original-label' }, 'Other'), group = new Node('DIV', { 'aria-labelledby': 'original-label' });
              group.append(new Node('BUTTON', { 'aria-pressed': 'true' }, 'Chat'), new Node('BUTTON', { 'aria-pressed': 'false' }, 'Work'));
              f.body.append(label, group);
              records.push({ type: 'attributes', target: label, attributeName: 'id', oldValue: 'original-label' },
                { type: 'attributes', target: label, attributeName: 'id', oldValue: 'temporary-label' });
            }
            productRecords(f, records);
          };
          const result = await f.run('inspect', expansionInput); rejected(result);
          const expected = ['new_moved_group', 'new_wrapped_moved_group', 'group_label', 'control_label', 'control_role', 'control_text', 'label_id'].includes(kind) ? 'product_history_ambiguous' : 'work_selected';
          expect(JSON.parse(result.debugStructure).productProofFailure).toBe(expected);
          expect(f.world.__computaModelFirstProof).toBeUndefined(); noSend(f, picker, send);
        }
      });

      test('record, child-list, depth and actual traversal limits reject rather than truncate semantic tails', async () => {
        for (const kind of ['records', 'children', 'depth', 'visits']) {
          const { f, picker, expand, send, prompt } = await collapsed();
          expand.onClick = () => {
            f.userBody.text = prompt;
            let records: any[];
            if (kind === 'records') records = Array.from({ length: 4_097 }, () => ({ type: 'attributes', target: f.composer, attributeName: 'aria-busy', oldValue: 'false' }));
            else if (kind === 'children') records = [{ type: 'childList', target: f.body,
              addedNodes: Array.from({ length: 4_097 }, () => new Node('SPAN')), removedNodes: [] }];
            else {
              const root = new Node('DIV'); let node = root;
              for (let i = 0; i < (kind === 'depth' ? 130 : 20); i++) {
                const child = new Node('DIV');
                if (kind === 'visits') node.append(...Array.from({ length: 1_000 }, () => new Node('SPAN')));
                node.append(child); node = child;
              }
              records = [{ type: 'childList', target: f.body, addedNodes: [root], removedNodes: [] }];
            }
            productRecords(f, records);
          };
          const result = await f.run('inspect', expansionInput); rejected(result);
          expect(JSON.parse(result.debugStructure).productProofFailure).toBe(kind === 'records' ? 'mutation_overflow' : 'mutation_scan_overflow');
          expect(f.world.__computaModelFirstProof).toBeUndefined(); noSend(f, picker, send);
        }
      });

      test('indexed child subtrees keep the last Work control and charge repeated historical edges', async () => {
        for (const kind of ['work_tail', 'repeated_edges', 'overlapping_labels']) {
          const { f, picker, expand, send, prompt } = await collapsed();
          expand.onClick = () => {
            f.userBody.text = prompt;
            const branch = new Node('DIV');
            const siblings = Array.from({ length: 1_400 }, () => new Node('SPAN'));
            branch.append(...siblings);
            const row = new Node('DIV');
            row.append(branch);
            let records;
            if (kind === 'work_tail') {
              const work = new Node('BUTTON', { 'aria-pressed': 'false' }, 'Work');
              branch.append(work);
              records = [{ type: 'childList', target: f.modeGroup, addedNodes: [row], removedNodes: [] },
                { type: 'childList', target: row, addedNodes: [branch], removedNodes: [] },
                { type: 'attributes', target: work, attributeName: 'aria-pressed', oldValue: 'true' }];
            } else if (kind === 'repeated_edges') {
              records = Array.from({ length: 24 }, (_, index) => ({ type: 'childList', target: branch,
                addedNodes: index % 2 ? siblings : [], removedNodes: index % 2 ? [] : siblings }));
            } else {
              // Each range shares the same sparse label list. Reading its
              // candidates repeatedly still consumes the batch's work budget.
              const roots = [new Node('DIV')];
              for (let i = 0; i < 35; i++) {
                const child = new Node('DIV'); roots[roots.length - 1].append(child); roots.push(child);
              }
              roots[roots.length - 1].append(...Array.from({ length: 1_000 },
                () => new Node('SPAN', { 'aria-label': 'Unrelated label' })));
              records = roots.map(root => ({ type: 'childList', target: f.userBody, addedNodes: [root], removedNodes: [] }));
            }
            productRecords(f, records);
          };
          const result = await f.run('inspect', expansionInput); rejected(result);
          expect(JSON.parse(result.debugStructure).productProofFailure)
            .toBe(kind === 'work_tail' ? 'work_selected' : 'mutation_scan_overflow');
          expect(f.world.__computaModelFirstProof).toBeUndefined(); noSend(f, picker, send);
        }
      });

      test('only exact disjoint editor class and style churn is excluded from the product budget', async () => {
        const { f, picker, expand, send, prompt } = await collapsed();
        expand.onClick = () => { f.userBody.text = prompt; productRecords(f, composerChurn(f, 1_100)); };
        const result = await f.run('inspect', expansionInput);
        expect(result.firstUserVerified).toBe(true); expect(f.world.__computaChatProductMode.invalidated).toBe(false);
        expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('editor presentation exclusion preserves transient Work selection and first-failure phase metadata', async () => {
        for (const attribute of ['aria-pressed', 'aria-checked']) {
          const { f, picker, expand, send, prompt } = await collapsed();
          if (attribute === 'aria-checked') {
            delete f.chatMode.values['aria-pressed']; delete f.workMode.values['aria-pressed'];
            f.chatMode.values.role = 'radio'; f.workMode.values.role = 'radio';
            f.chatMode.values['aria-checked'] = 'true'; f.workMode.values['aria-checked'] = 'false';
          }
          expand.onClick = () => {
            f.userBody.text = prompt;
            const saved = f.world.__computaChatSubmissionState;
            f.world.__computaChatSubmissionState = { document: f.document, owner: f.world.__computaChatProductMode.owner,
              pending: { phase: 'send_claimed' } };
            productRecords(f, [...composerChurn(f, 1_100), { type: 'attributes', target: f.workMode,
              attributeName: attribute, oldValue: 'true' }]);
            f.world.__computaChatSubmissionState.pending.phase = 'verified';
            productRecords(f, [{ type: 'attributes', target: f.composer, attributeName: 'class', oldValue: 'PRIVATE LATER' }]);
            f.world.__computaChatSubmissionState = saved;
          };
          const result = await f.run('inspect', expansionInput); rejected(result);
          expect(JSON.parse(result.debugStructure)).toMatchObject({ productProofFailure: 'work_selected',
            productMutationRelevantCount: 1, productMutationIgnoredCount: 1_000,
            productMutationHistogram: { version: 1, phase: 'send_claimed', capped: true,
              types: { attributes: 1_000, childList: 0, characterData: 0, other: 0 },
              scopes: { trackedProduct: 1, message: 0, composer: 1_000, other: 0 },
              composerAttributes: { class: 550, style: 550, other: 0 } } });
          const proof = f.world.__computaChatProductMode, histogram = proof.productMutationHistogram;
          expect(Object.isFrozen(histogram)).toBe(true);
          expect(Object.isFrozen(histogram.composerAttributes)).toBe(true);
          for (const malformed of [
            { ...histogram, phase: 'PRIVATE PHASE' },
            { ...histogram, PRIVATE_EXTRA: 'PRIVATE CONTENT' },
            { ...histogram, types: { ...histogram.types, attributes: 'PRIVATE COUNT' } },
            { ...histogram, scopes: { ...histogram.scopes, other: 1_001 } },
          ]) {
            proof.productMutationHistogram = malformed;
            const again = await f.run('inspect', expansionInput), serialized = JSON.stringify(again);
            expect(serialized).not.toContain('PRIVATE'); expect(serialized).not.toContain('productMutationHistogram');
          }
          proof.productMutationHistogram = histogram;
          expect(f.world.__computaModelFirstProof).toBeUndefined(); noSend(f, picker, send);
        }
      });

      test('ambiguous editor provenance and oversized or unknown batches retain the conservative budget', async () => {
        for (const kind of ['ancestor', 'tracked', 'duplicate', 'control', 'relabel', 'referenced_label', 'message_referenced_label',
          'message_referenced_label_childlist',
          'editor_label', 'editor_descendant_label', 'editor_ancestor_label', 'reference_limit', 'reference_size',
          'moved', 'unknown', 'unknown_children', 'oversized_children', 'prescan_limit']) {
          const { f, picker, expand, send, prompt } = await collapsed();
          expand.onClick = () => {
            f.userBody.text = prompt;
            const records = composerChurn(f, kind === 'prescan_limit' ? 4_097 : 513);
            if (kind === 'ancestor') records.forEach(record => { record.target = f.body; });
            if (kind === 'tracked') records.forEach(record => { record.target = f.modeGroup; });
            if (kind === 'duplicate') f.body.append(new Node('DIV', { id: 'prompt-textarea', contenteditable: 'true' }));
            if (kind === 'control') f.composer.append(new Node('BUTTON'));
            if (['editor_label', 'editor_descendant_label', 'editor_ancestor_label'].includes(kind)) {
              const id = 'editor-related-label';
              if (kind === 'editor_label') f.composer.values.id = id;
              if (kind === 'editor_descendant_label') f.composer.append(new Node('SPAN', { id }));
              if (kind === 'editor_ancestor_label') f.composer.parentElement.values.id = id;
              // Preserve editor recognition independently of its ID.
              f.composer.values['aria-label'] = 'Ask ChatGPT';
              f.body.append(new Node('DIV', { 'aria-labelledby': id }));
            }
            if (kind === 'reference_limit') for (let i = 0; i < 129; i++) f.body.append(new Node('DIV', { 'aria-labelledby': `label-${i}` }));
            if (kind === 'reference_size') f.body.append(new Node('DIV', { 'aria-labelledby': 'x'.repeat(1_025) }));
            if (kind === 'relabel') records.push({ type: 'attributes', target: f.composer,
              attributeName: 'aria-label', oldValue: 'Composer mode' });
            if (kind === 'referenced_label') records.push({ type: 'attributes', target: f.modeGroup,
              attributeName: 'aria-labelledby', oldValue: 'PRIVATE LABEL ID' });
            if (kind === 'message_referenced_label' || kind === 'message_referenced_label_childlist') {
              f.userBody.values.id = 'transient-label';
              const group = new Node('DIV', { 'aria-labelledby': 'transient-label' });
              const work = new Node('BUTTON', { 'aria-pressed': 'false' }, 'Work'); group.append(work); f.body.append(group);
              records.push(kind === 'message_referenced_label'
                ? { type: 'characterData', target: { nodeType: 3, parentElement: f.userBody }, oldValue: 'Composer mode' } as any
                : { type: 'childList', target: f.userBody, addedNodes: [new Node('SPAN', {}, 'Current label')],
                  removedNodes: [new Node('SPAN', {}, 'Composer mode')] } as any);
              records.push({ type: 'attributes', target: work, attributeName: 'aria-pressed', oldValue: 'true' });
            }
            if (kind === 'moved') records.push({ type: 'childList', target: f.modeGroup,
              addedNodes: [f.composer], removedNodes: [f.composer] } as any);
            if (kind === 'unknown') records.push({ type: 'PRIVATE_UNKNOWN', target: f.composer } as any);
            if (kind === 'unknown_children') records.unshift({ type: 'childList', target: f.modeGroup,
              addedNodes: { length: 1 }, removedNodes: [] } as any);
            if (kind === 'oversized_children') records.push({ type: 'childList', target: f.userBody,
              addedNodes: Array.from({ length: 129 }, () => new Node('SPAN')), removedNodes: [] } as any);
            records.push({ type: 'attributes', target: f.workMode, attributeName: 'aria-pressed', oldValue: 'true' });
            productRecords(f, records);
          };
          const result = await f.run('inspect', expansionInput); rejected(result);
          expect(['work_selected', 'product_history_ambiguous', 'mutation_overflow', 'mutation_uninspectable', 'mutation_scan_overflow'])
            .toContain(JSON.parse(result.debugStructure).productProofFailure);
          expect(f.world.__computaModelFirstProof).toBeUndefined(); noSend(f, picker, send);
        }
      });

      test('product provenance ignores more than 512 message-only rendering mutations during first expansion', async () => {
        const { f, picker, expand, send, prompt } = await collapsed();
        expand.onClick = () => { f.userBody.text = prompt; productRecords(f, messageChurn(f, 768)); };
        const result = await f.run('inspect', expansionInput);
        expect(result.firstUserVerified).toBe(true); expect(f.world.__computaChatProductMode.invalidated).toBe(false);
        expect(JSON.parse(result.firstUserDebugStructure).productProofFailure).toBeUndefined();
        expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('a transient Work selection hidden among message churn still revokes pressed and checked controls', async () => {
        for (const attribute of ['aria-pressed', 'aria-checked']) {
          const { f, picker, expand, send, prompt } = await collapsed();
          if (attribute === 'aria-checked') {
            delete f.chatMode.values['aria-pressed']; delete f.workMode.values['aria-pressed'];
            f.chatMode.values.role = 'radio'; f.workMode.values.role = 'radio';
            f.chatMode.values['aria-checked'] = 'true'; f.workMode.values['aria-checked'] = 'false';
          }
          f.modeGroup.values['aria-hidden'] = 'true';
          expand.onClick = () => {
            f.userBody.text = prompt;
            productRecords(f, [...messageChurn(f, 800), { type: 'attributes', target: f.workMode,
              attributeName: attribute, oldValue: 'true' }]);
          };
          const result = await f.run('inspect', expansionInput); rejected(result);
          expect(JSON.parse(result.debugStructure)).toMatchObject({ expansionContextFailure: 'product',
            productProofFailure: 'work_selected', productMutationRelevantCount: 1, productMutationIgnoredCount: 800 });
          expect(result.debugStructure).not.toContain('PRIVATE'); expect(f.world.__computaModelFirstProof).toBeUndefined();
          expect(expand.clicks).toBe(1); noSend(f, picker, send);
        }
      });

      test('tracked product groups remain authoritative after moving into a message or detaching', async () => {
        for (const disposition of ['moved', 'detached', 'message_marked']) {
          const { f, picker, root, expand, send, prompt } = await collapsed();
          expand.onClick = () => {
            f.userBody.text = prompt;
            const records = messageChurn(f, 700);
            if (disposition === 'message_marked') {
              f.modeGroup.values['data-user-message-bubble'] = '';
              records.push({ type: 'attributes', target: f.modeGroup, attributeName: 'data-user-message-bubble', oldValue: null });
            } else {
              f.body.children = f.body.children.filter((node: any) => node !== f.modeGroup);
              records.push({ type: 'childList', target: f.body, removedNodes: [f.modeGroup], addedNodes: [] });
              if (disposition === 'moved') {
                root.append(f.modeGroup);
                records.push({ type: 'childList', target: root, removedNodes: [], addedNodes: [f.modeGroup] });
              } else { f.modeGroup.parentElement = null; f.modeGroup.connected = false; }
            }
            records.push({ type: 'attributes', target: f.workMode, attributeName: 'aria-pressed', oldValue: 'true' });
            productRecords(f, records);
          };
          const result = await f.run('inspect', expansionInput); rejected(result);
          expect(f.world.__computaChatProductMode.invalidated).toBe(true);
          expect(JSON.parse(result.debugStructure).productProofFailure).toBe('work_selected');
          expect(f.world.__computaModelFirstProof).toBeUndefined(); expect(expand.clicks).toBe(1); noSend(f, picker, send);
        }
      });

      test('new Work descendants of a tracked group moved into a message cannot escape provenance', async () => {
        const { f, picker, root, expand, send, prompt } = await collapsed();
        expand.onClick = () => {
          f.userBody.text = prompt;
          f.body.children = f.body.children.filter((node: any) => node !== f.modeGroup); root.append(f.modeGroup);
          const oldWork = f.workMode, replacement = new Node('BUTTON', { 'aria-pressed': 'false' }, 'Work');
          f.modeGroup.children = f.modeGroup.children.filter((node: any) => node !== oldWork); f.modeGroup.append(replacement);
          productRecords(f, [...messageChurn(f, 600),
            { type: 'childList', target: root, addedNodes: [f.modeGroup], removedNodes: [] },
            { type: 'childList', target: f.modeGroup, addedNodes: [replacement], removedNodes: [oldWork] },
            { type: 'attributes', target: replacement, attributeName: 'aria-pressed', oldValue: 'true' }]);
        };
        const result = await f.run('inspect', expansionInput); rejected(result);
        expect(JSON.parse(result.debugStructure).productProofFailure).toBe('work_selected');
        expect(f.world.__computaModelFirstProof).toBeUndefined(); noSend(f, picker, send);
      });

      test('a Work control mounted in a tracked group then moved into a message retains its observed provenance', async () => {
        const { f, picker, root, expand, send, prompt } = await collapsed();
        expand.onClick = () => {
          f.userBody.text = prompt;
          const replacement = new Node('BUTTON', { 'aria-pressed': 'false' }, 'Work'); root.append(replacement);
          productRecords(f, [...messageChurn(f, 600),
            { type: 'childList', target: f.modeGroup, addedNodes: [replacement], removedNodes: [] },
            { type: 'attributes', target: replacement, attributeName: 'aria-pressed', oldValue: 'true' },
            { type: 'childList', target: f.modeGroup, addedNodes: [], removedNodes: [replacement] },
            { type: 'childList', target: root, addedNodes: [replacement], removedNodes: [] }]);
        };
        const result = await f.run('inspect', expansionInput); rejected(result);
        expect(JSON.parse(result.debugStructure).productProofFailure).toBe('work_selected');
        expect(f.world.__computaModelFirstProof).toBeUndefined(); expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('a detached conversation-authored product group cannot become trusted while rendering expands', async () => {
        const { f, picker, root, expand, send, prompt } = await collapsed();
        expand.onClick = () => {
          f.userBody.text = prompt;
          const authored = new Node('DIV', { 'aria-label': 'Composer mode' });
          const work = new Node('BUTTON', { 'aria-pressed': 'false' }, 'Work'); authored.append(work); authored.connected = false;
          productRecords(f, [...messageChurn(f, 600),
            { type: 'childList', target: root, addedNodes: [authored], removedNodes: [] },
            { type: 'attributes', target: work, attributeName: 'aria-pressed', oldValue: 'true' },
            { type: 'childList', target: root, addedNodes: [], removedNodes: [authored] }]);
          expect(f.world.__computaChatProductMode.groups.has(authored)).toBe(false);
          expect(f.world.__computaChatProductMode.works.has(work)).toBe(false);
        };
        const result = await f.run('inspect', expansionInput);
        expect(result.firstUserVerified).toBe(true); expect(f.world.__computaChatProductMode.invalidated).toBe(false);
        expect(JSON.parse(result.firstUserDebugStructure).productProofFailure).toBeUndefined();
        expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('unsupported attributes fail closed and preserve first-cause bounded counts', async () => {
        const { f, picker, expand, send, prompt } = await collapsed();
        expand.onClick = () => {
          f.userBody.text = prompt;
          productRecords(f, [...messageChurn(f, 1_100), ...Array.from({ length: 513 }, () => ({
            type: 'attributes', target: f.composer, attributeName: 'data-unknown', oldValue: 'PRIVATE OLD ATTRIBUTE' }))]);
          productRecords(f, [{ type: 'attributes', target: f.workMode, attributeName: 'aria-pressed', oldValue: 'true' }]);
        };
        const result = await f.run('inspect', expansionInput); rejected(result);
        expect(JSON.parse(result.debugStructure)).toMatchObject({ productProofFailure: 'mutation_uninspectable',
          productMutationRelevantCount: 1, productMutationIgnoredCount: 1_000 });
        expect(result.debugStructure).not.toContain('PRIVATE'); expect(f.world.__computaModelFirstProof).toBeUndefined();
        expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('message records adding recognized product groups remain relevant to the mutation budget', async () => {
        const { f, picker, root, expand, send, prompt } = await collapsed();
        expand.onClick = () => {
          f.userBody.text = prompt;
          const group = new Node('DIV', { 'aria-label': 'Composer mode' });
          root.append(group);
          productRecords(f, Array.from({ length: 4_097 }, () => ({ type: 'childList', target: root, addedNodes: [group], removedNodes: [] })));
        };
        const result = await f.run('inspect', expansionInput); rejected(result);
        expect(['mutation_overflow', 'mutation_scan_overflow']).toContain(JSON.parse(result.debugStructure).productProofFailure);
        expect(JSON.parse(result.debugStructure)).toMatchObject({ productMutationRelevantCount: 1_000, productMutationIgnoredCount: 0 });
        expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      const moveRoute = (f: any, url: string) => { f.document.URL = url; f.location.pathname = new URL(url).pathname; };
      const continuation = (fromURL: string, toURL: string) => ({ ...expansionInput,
        firstUserExpansionRouteContinuation: [{ fromURL, toURL }] });
      const routeChain = (root: string, local: string, final: string) => ({ ...expansionInput,
        firstUserExpansionRouteContinuation: [{ fromURL: root, toURL: local }, { fromURL: local, toURL: final }] });
      const crossedExpansion = async () => {
        const stage = await collapsed(), fromURL = stage.f.document.URL;
        const toURL = 'https://chatgpt.com/c/local-chatgpt:owned-expansion?temporary-chat=true';
        stage.expand.onClick = () => { stage.f.userBody.text = stage.prompt; moveRoute(stage.f, toURL); };
        const first = await stage.f.run('inspect', expansionInput); rejected(first);
        expect(JSON.parse(first.debugStructure)).toMatchObject({ expansionOutcome: 'context_changed', expansionContextFailure: 'url' });
        return { ...stage, fromURL, toURL };
      };

      test('native-certified first route continues the same expanded body without another click or Send', async () => {
        const { f, picker, expand, send, prompt, fromURL, toURL } = await crossedExpansion();
        const deadline = f.world.__computaModelFirstExpansion.deadline;
        const result = await f.run('inspect', continuation(fromURL, toURL));
        const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(prompt));
        expect(result.firstUserFingerprint).toBe([...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join(''));
        expect(result.firstUserVerified).toBe(true); expect(JSON.parse(result.firstUserDebugStructure).expansionOutcome).toBe('expanded');
        expect(result.firstUserDebugStructure).not.toContain(fromURL); expect(result.firstUserDebugStructure).not.toContain(toURL);
        expect(f.world.__computaModelFirstExpansion.deadline).toBe(deadline);
        expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('two certified monotonic route edges share the original expansion and absolute deadline', async () => {
        const { f, picker, expand, send, prompt } = await collapsed(), fromURL = f.document.URL;
        const local = 'https://chatgpt.com/c/local-chatgpt:owned-two-edge?temporary-chat=true';
        const final = 'https://chatgpt.com/c/owned-two-edge-public?temporary-chat=true';
        expand.onClick = () => moveRoute(f, local);
        rejected(await f.run('inspect', expansionInput));
        const deadline = f.world.__computaModelFirstExpansion.deadline;
        f.advanceTime(200);
        const pending = f.run('inspect', continuation(fromURL, local)); await Promise.resolve();
        f.userBody.text = prompt; moveRoute(f, final); notify(f);
        const crossed = await pending; rejected(crossed);
        expect(JSON.parse(crossed.debugStructure).expansionContextFailure).toBe('url');
        expect(f.world.__computaModelFirstExpansion.routeURL).toBe(local);
        expect((await f.run('inspect', routeChain(fromURL, local, final))).firstUserVerified).toBe(true);
        expect(f.world.__computaModelFirstExpansion.deadline).toBe(deadline);
        expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('an unconsumed first route receipt survives a native-certified public promotion before the next inspect', async () => {
        const { f, picker, expand, send, fromURL, toURL } = await crossedExpansion();
        const final = 'https://chatgpt.com/c/owned-pre-entry-public?temporary-chat=true';
        const candidate = f.world.__computaModelFirstExpansion, deadline = candidate.deadline;
        expect(candidate.routeURL).toBe(fromURL); moveRoute(f, final); f.advanceTime(200);
        const result = await f.run('inspect', routeChain(fromURL, toURL, final));
        expect(result.firstUserVerified).toBe(true); expect(candidate.routeURL).toBe(final);
        expect(candidate.deadline).toBe(deadline); expect(expand.clicks).toBe(1); noSend(f, picker, send);
        expect(result.firstUserDebugStructure).not.toContain(fromURL);
        expect(result.firstUserDebugStructure).not.toContain(toURL);
        expect(result.firstUserDebugStructure).not.toContain(final);
      });

      test('an exact two-edge chain cannot extend the deadline or rescue changed private lineage', async () => {
        for (const condition of ['deadline', 'owner', 'prompt', 'body', 'product', 'temporary']) {
          const stage = await crossedExpansion(), { f, fromURL, toURL } = stage;
          const final = 'https://chatgpt.com/c/owned-pre-entry-rejected?temporary-chat=true';
          moveRoute(f, final);
          if (condition === 'deadline') f.advanceTime(1_801);
          if (condition === 'owner') f.world.__computaModelOwner = 'PRIVATE WRONG OWNER';
          if (condition === 'prompt') f.world.__computaModelFirstPrompt += 'PRIVATE WRONG PROMPT';
          if (condition === 'body') f.userBody.text = stage.prompt.replace('PRIVATE LONG', 'PRIVATE WRONG');
          if (condition === 'product') { f.workMode.values['aria-pressed'] = 'true'; f.chatMode.values['aria-pressed'] = 'false'; }
          if (condition === 'temporary') f.temporary.connected = false;
          const result = await f.run('inspect', routeChain(fromURL, toURL, final));
          if (condition === 'owner') expect(result).toMatchObject({ error: 'document_changed', detail: 'owner_token' });
          else rejected(result);
          expect(JSON.stringify(result)).not.toContain('PRIVATE WRONG');
          expect(f.world.__computaModelFirstProof).toBeUndefined(); expect(stage.expand.clicks).toBe(1);
          noSend(f, stage.picker, stage.send);
        }
      });

      test('empty, discontinuous, repeated and over-budget native receipt chains fail without a new display click', async () => {
        for (const alter of [
          (edges: any[]) => [],
          (edges: any[]) => [edges[0], { ...edges[1], fromURL: 'https://chatgpt.com/c/unrelated-local' }],
          (edges: any[]) => [edges[0], { fromURL: edges[0].toURL, toURL: edges[0].fromURL }],
          (edges: any[]) => [edges[0], edges[0], edges[1]],
          (edges: any[]) => [{ ...edges[0], privateValue: 'PRIVATE EXTRA' }, edges[1]],
          (edges: any[]) => [{ fromURL: edges[0].fromURL, toURL: edges[0].fromURL }, edges[1]],
        ]) {
          const stage = await crossedExpansion(), final = 'https://chatgpt.com/c/owned-chain-invalid?temporary-chat=true';
          moveRoute(stage.f, final);
          const request = routeChain(stage.fromURL, stage.toURL, final);
          request.firstUserExpansionRouteContinuation = alter(request.firstUserExpansionRouteContinuation);
          rejected(await stage.f.run('inspect', request)); expect(stage.f.world.__computaModelFirstProof).toBeUndefined();
          expect(stage.expand.clicks).toBe(1); noSend(stage.f, stage.picker, stage.send);
        }
      });

      test('missing, mismatched or malformed continuation authority cannot rescue a consumed route failure', async () => {
        for (const alter of [
          (request: any) => { delete request.firstUserExpansionRouteContinuation; },
          (request: any) => { request.firstUserExpansionRouteContinuation[0].fromURL = 'https://chatgpt.com/c/foreign'; },
          (request: any) => { request.firstUserExpansionRouteContinuation[0].toURL = 'https://chatgpt.com/c/foreign'; },
          (request: any) => { request.firstUserExpansionRouteContinuation[0].extra = true; },
          (request: any) => { request.firstUserExpansionRouteContinuation = true; },
          (request: any) => { request.allowFirstUserExpansion = false; },
          (request: any) => { request.allowFirstUserBinding = false; },
          (request: any) => { request.expectedFirstUserFingerprint = 'a'.repeat(64); },
          (request: any) => { request.firstUserExpansionModelChoice = choice(target); },
        ]) {
          const { f, picker, expand, send, fromURL, toURL } = await crossedExpansion();
          const request = continuation(fromURL, toURL); alter(request);
          rejected(await f.run('inspect', request)); expect(f.world.__computaModelFirstProof).toBeUndefined();
          expect(expand.clicks).toBe(1); noSend(f, picker, send);
        }
      });

      test('certified route continuation preserves body, prompt, count, product and temporary rejection', async () => {
        for (const [predicate, mutate] of [
          ['root', (stage: any) => replaceFirstRoot(stage.f, stage.root, stage.f.userBody)],
          ['prompt', (stage: any) => { stage.f.world.__computaModelFirstPrompt += 'PRIVATE MUTATION'; }],
          ['user_count', (stage: any) => stage.f.appendUser('PRIVATE SECOND MESSAGE')],
          ['temporary', (stage: any) => { stage.f.temporary.connected = false; }],
          ['product', (stage: any) => { stage.f.chatMode.values['aria-pressed'] = 'false'; stage.f.workMode.values['aria-pressed'] = 'true'; }],
        ] as [string, (stage: any) => void][]) {
          const stage = await crossedExpansion(); mutate(stage);
          const result = await stage.f.run('inspect', { ...continuation(stage.fromURL, stage.toURL), expectedUserCounts: [1, 2] });
          rejected(result); expect(JSON.parse(result.debugStructure).expansionContextFailure).toBe(predicate);
          expect(stage.f.world.__computaModelFirstProof).toBeUndefined(); expect(stage.expand.clicks).toBe(1);
          noSend(stage.f, stage.picker, stage.send);
        }
      });

      test('URL change accompanied by destructive drift is never classified as URL-only continuation', async () => {
        const { f, picker, expand, send, prompt } = await collapsed(), fromURL = f.document.URL;
        const toURL = 'https://chatgpt.com/c/local-chatgpt:owned-and-foreign?temporary-chat=true';
        expand.onClick = () => { f.userBody.text = prompt; moveRoute(f, toURL); f.world.__computaModelFirstPrompt += 'PRIVATE DRIFT'; };
        const first = await f.run('inspect', expansionInput); rejected(first);
        expect(JSON.parse(first.debugStructure).expansionContextFailure).toBe('prompt');
        f.world.__computaModelFirstPrompt = prompt;
        rejected(await f.run('inspect', continuation(fromURL, toURL)));
        expect(f.world.__computaModelFirstProof).toBeUndefined(); expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('continuation neither extends an expired deadline nor grants cleanup or model-only authority', async () => {
        for (const action of ['expired', 'cleanup', 'stop', 'verifyModel', 'verifyProductMode', 'prepare', 'insert', 'submit']) {
          const { f, picker, expand, send, fromURL, toURL } = await crossedExpansion();
          if (action === 'expired') f.advanceTime(1_801);
          const result = await f.run(action === 'expired' ? 'inspect' : action, continuation(fromURL, toURL)); rejected(result);
          expect(JSON.parse(result.debugStructure).expansionContextFailure).toBe(action === 'expired' ? 'deadline' : 'continuation');
          expect(f.world.__computaModelFirstProof).toBeUndefined(); expect(expand.clicks).toBe(1); noSend(f, picker, send);
        }
      });

      test('a URL transition cannot conceal incompatible text and revive it after later restoration', async () => {
        const { f, picker, expand, send, prompt } = await collapsed(), fromURL = f.document.URL;
        const toURL = 'https://chatgpt.com/c/local-chatgpt:text-drift?temporary-chat=true';
        expand.onClick = () => { f.userBody.text = prompt.replace('PRIVATE LONG', 'PRIVATE OTHER'); moveRoute(f, toURL); };
        const first = await f.run('inspect', expansionInput); rejected(first);
        expect(JSON.parse(first.debugStructure).expansionOutcome).toBe('text_mismatch');
        f.userBody.text = prompt;
        rejected(await f.run('inspect', continuation(fromURL, toURL)));
        expect(f.world.__computaModelFirstProof).toBeUndefined(); expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('synchronous expansion binds without recurring polling or an extra Send', async () => {
        const { f, picker, expand, send, prompt } = await collapsed();
        expand.onClick = () => { f.userBody.text = prompt; };
        expect((await f.run('inspect', expansionInput)).firstUserVerified).toBe(true);
        expect(expand.clicks).toBe(1); expect(f.scheduledDelays).toHaveLength(0); noSend(f, picker, send);
      });

      test('Markdown delimiter loss rejects expansion while JSON escapes preserve strict ownership', async () => {
        const text = '```swift\\nlet x = 1\\n``` and ```json\\n{}\\n``` and ```text\\nkept\\n```';
        const request = JSON.stringify({ model: 'browser/chatgpt', input: text });
        for (const escaped of [false, true]) {
          const { f, picker, expand, send } = await collapsed();
          const json = escaped ? request.replaceAll('`', '\\u0060') : request;
          expect(JSON.parse(json)).toEqual(JSON.parse(request));
          const outbound = f.userBody.text + 'x'.repeat(10_000) + '\n' + json + '\n\n' + markerLine;
          const rendered = outbound.replaceAll('`', '');
          expect(outbound.length - rendered.length).toBe(escaped ? 0 : 18);
          f.world.__computaModelFirstPrompt = outbound;
          expand.onClick = () => { f.userBody.text = rendered; };
          const result = await f.run('inspect', expansionInput);
          if (escaped) {
            expect(result.firstUserVerified).toBe(true);
            expect((await f.run('inspect', expansionInput)).firstUserFingerprint).toBe(result.firstUserFingerprint);
            f.userBody.text = rendered.replace('let x = 1', 'let x = 2');
            rejected(await f.run('inspect', expansionInput));
          } else {
            rejected(result);
            expect(JSON.parse(result.debugStructure).expansionOutcome).toBe('text_mismatch');
            expect(f.world.__computaModelFirstProof).toBeUndefined();
          }
          expect(expand.clicks).toBe(1); noSend(f, picker, send);
        }
      });

      test('completed provider rendering binds its actual digest when one whitespace run loses twelve source characters', async () => {
        const { f, picker, expand, send } = await collapsed();
        // The live first-message body was twelve characters shorter than the
        // outbound source after a successful display expansion. Preserve its
        // observed exact 10,240-character prefix and model/product context.
        const prefix = f.userBody.text;
        const suffix = '\nUse schema_0 and schema_1' + '\n'.repeat(13) + markerLine;
        const outbound = prefix + 'x'.repeat(46_593 - prefix.length - suffix.length) + suffix;
        const rendered = outbound.replace(/\n{2,}/g, '\n');
        expect(outbound.length).toBe(46_593); expect(rendered.length).toBe(46_581);
        expect(rendered.startsWith(prefix)).toBe(true); expect(rendered).not.toBe(outbound);
        f.world.__computaModelFirstPrompt = outbound;
        expand.onClick = () => { f.userBody.text = rendered; };
        const result = await f.run('inspect', { ...expansionInput, expectedModelChoice: choice(initial) });
        const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(rendered));
        const expectedFingerprint = [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('');
        expect(result).toMatchObject({ firstUserVerified: true, firstUserMarkerVerified: true,
          firstUserFingerprint: expectedFingerprint });
        expect(JSON.parse(result.firstUserDebugStructure)).toMatchObject({ textLength: 46_581,
          expansionOutcome: 'expanded', markerFinalLine: true, markerOccurrences: 1,
          snapshot: { rootSame: true, bodySame: true, textSame: true } });
        expect((await f.run('inspect', { ...expansionInput, expectedModelChoice: choice(initial) })).firstUserFingerprint).toBe(expectedFingerprint);
        f.userBody.text = rendered.replace('schema_0', 'foreign_schema');
        rejected(await f.run('inspect', expansionInput));
        expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('ASCII line breaks inside the captured prefix share the full-message whitespace policy through partial and final rendering', async () => {
        for (const delayed of [false, true]) {
          const { f, picker, expand, send, prompt } = await collapsed();
          const rendered = prompt.replace('PRIVATE LONG', 'PRIVATE ' + '\n'.repeat(15) + 'LONG');
          let clicked!: () => void; const click = new Promise<void>(resolve => { clicked = resolve; });
          expand.onClick = () => { if (!delayed) f.userBody.text = rendered; clicked(); };
          let settled = false;
          const pending = f.run('inspect', expansionInput).then((result: any) => { settled = true; return result; });
          await click; const deadline = f.world.__computaModelFirstExpansion.deadline;
          if (delayed) {
            f.userBody.text = rendered.slice(0, 20_000); notify(f); await Promise.resolve();
            expect(settled).toBe(false); expect(f.world.__computaModelFirstProof).toBeUndefined();
            f.userBody.text = rendered; notify(f);
          }
          const result = await pending;
          expect(result.firstUserVerified).toBe(true);
          expect(JSON.parse(result.firstUserDebugStructure)).toMatchObject({ expansionOutcome: 'expanded',
            expansionTextAnalyzed: true, expansionClicked: true, expansionExactPrefixMatches: false,
            expansionASCIIPrefixMatches: true, expansionASCIIPromptMatches: true, expansionFirstMismatchClass: 'none',
            expansionUnicodeSpaceCount: 0, expansionFormatCount: 0 });
          expect(f.world.__computaModelFirstExpansion.deadline).toBe(deadline);
          const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(rendered));
          expect(result.firstUserFingerprint).toBe([...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join(''));
          expect(result.firstUserDebugStructure).not.toContain('PRIVATE'); expect(result.firstUserDebugStructure).not.toContain(firstMarker);
          expect(expand.clicks).toBe(1); noSend(f, picker, send);
        }
      });

      test('prefix punctuation and Unicode whitespace or format changes fail with latched content-free diagnostics and no replay', async () => {
        for (const [replacement, kind, spaces, formats] of [
          ['!', 'punctuation', 0, 0], ['\u00a0', 'unicode_space', 1, 0], ['\u2028', 'unicode_space', 1, 0],
          ['\u2029', 'unicode_space', 1, 0], ['\u200b', 'format', 0, 1], ['\ufeff', 'format', 0, 1],
        ] as [string, string, number, number][]) {
          const { f, picker, expand, send, prompt } = await collapsed();
          expand.onClick = () => { f.userBody.text = replacement === '!' ? prompt.replace('LONG', 'L!NG')
            : prompt.replace('PRIVATE LONG', 'PRIVATE' + replacement + 'LONG'); };
          const result = await f.run('inspect', expansionInput); rejected(result);
          const diagnostic = JSON.parse(result.debugStructure);
          expect(diagnostic).toMatchObject({ expansionOutcome: 'text_mismatch', expansionTextAnalyzed: true,
            expansionClicked: true, expansionExactPrefixMatches: false, expansionASCIIPrefixMatches: false,
            expansionASCIIPromptMatches: false, expansionFirstMismatchClass: kind,
            expansionUnicodeSpaceCount: spaces, expansionFormatCount: formats,
            expansionExpectedUnicodeSpaceCount: 0, expansionExpectedFormatCount: 0, expansionFirstMismatchOffset: replacement === '!' ? 9 : 7 });
          const latched = { ...f.world.__computaModelFirstExpansion.textDiagnostic };
          f.userBody.text = prompt;
          rejected(await f.run('inspect', expansionInput));
          expect(f.world.__computaModelFirstExpansion.textDiagnostic).toEqual(latched);
          expect(f.world.__computaModelFirstProof).toBeUndefined(); expect(expand.clicks).toBe(1); noSend(f, picker, send);
        }
      });

      test('prefix normalization cannot authorize a display click after text changes during the model precheck', async () => {
        const { f, picker, expand, send, prompt } = await collapsed({ genericHeader: true });
        const click = picker.trigger.onClick;
        picker.trigger.onClick = () => { click(); f.userBody.text = prompt.replace('PRIVATE LONG', 'PRIVATE \nLONG'); };
        const result = await f.run('inspect', expansionInput); rejected(result);
        expect(JSON.parse(result.debugStructure)).toMatchObject({ expansionOutcome: 'text_mismatch', expansionClicked: false,
          expansionTextAnalyzed: true, expansionASCIIPrefixMatches: true, expansionASCIIPromptMatches: true });
        expect(f.world.__computaModelFirstProof).toBeUndefined(); expect(expand.clicks).toBe(0); noSend(f, picker, send);
      });

      test('normalized completion waits for its one actual mutation and retains the same bounded event budget', async () => {
        const { f, picker, expand, send, prompt } = await collapsed();
        const suffix = '\nUse schema\n\n' + markerLine;
        const body = prompt.slice(0, -('\n\n' + markerLine).length);
        const outbound = body.slice(0, 12_000) + '\n\n\n' + body.slice(12_000) + suffix;
        f.world.__computaModelFirstPrompt = outbound;
        let clicked!: () => void; const click = new Promise<void>(resolve => { clicked = resolve; });
        expand.onClick = () => clicked();
        let settled = false;
        const pending = f.run('inspect', expansionInput).then((result: any) => { settled = true; return result; });
        await click; await Promise.resolve();
        expect(settled).toBe(false); expect(f.world.__computaModelFirstProof).toBeUndefined();
        f.userBody.text = outbound.slice(0, 20_000).replace(/\n{2,}/g, '\n'); notify(f); await Promise.resolve();
        expect(settled).toBe(false); expect(f.world.__computaModelFirstProof).toBeUndefined();
        f.userBody.text = outbound.replace(/\n{2,}/g, '\n'); notify(f);
        expect((await pending).firstUserVerified).toBe(true);
        expect(f.scheduledDelays.filter((delay: number) => delay > 1_000)).toHaveLength(1);
        expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('completed bodies reject changed exact prefixes, duplicate or nonfinal markers and oversized text', async () => {
        for (const mutate of [
          (text: string) => 'foreign-prefix' + text.slice('foreign-prefix'.length),
          (text: string) => text.replace(/\n\nComputa session marker:/, '\ninline ' + markerLine + '\n\nComputa session marker:'),
          (text: string) => text + '\nPRIVATE TRAILING BODY',
          (text: string) => text.replace(markerLine, markerLine + '-changed'),
          (text: string) => text.slice(0, 10_240) + 'x'.repeat(180_201) + '\n\n' + markerLine,
        ]) {
          const { f, picker, expand, send, prompt } = await collapsed();
          expand.onClick = () => { f.userBody.text = mutate(prompt); };
          const result = await f.run('inspect', expansionInput); rejected(result);
          expect(JSON.parse(result.debugStructure).expansionOutcome).toBe('text_mismatch');
          expect(f.world.__computaModelFirstProof).toBeUndefined(); expect(expand.clicks).toBe(1); noSend(f, picker, send);
        }
      });

      test('an intact prefix and final marker cannot excuse changed middle, suffix, whitespace boundaries or Markdown delimiters', async () => {
        for (const mutate of [
          (text: string) => text.slice(0, 15_000) + 'foreign' + text.slice(15_007),
          (text: string) => text.replace('schema_0 and schema_1', 'schema_0 or schema_1'),
          (text: string) => text.replace('schema_0 and schema_1', 'schema_0and schema_1'),
          (text: string) => text.replace('`literal_code`', 'literal_code'),
          (text: string) => text.replace('schema_0 and schema_1', 'schema_0\u00a0and schema_1'),
        ]) {
          const { f, picker, expand, send, prompt } = await collapsed();
          const outbound = prompt.replace('\n\n' + markerLine, '\nUse schema_0 and schema_1 and `literal_code`\n\n' + markerLine);
          f.world.__computaModelFirstPrompt = outbound;
          expand.onClick = () => { f.userBody.text = mutate(outbound); };
          const result = await f.run('inspect', expansionInput); rejected(result);
          expect(JSON.parse(result.debugStructure)).toMatchObject({ markerFinalLine: true, expansionOutcome: 'text_mismatch' });
          expect(f.world.__computaModelFirstProof).toBeUndefined(); expect(expand.clicks).toBe(1); noSend(f, picker, send);
        }
      });

      test('provider-normalized full-body rejection diagnostics use the mutated body and never bind after context or physical node drift', async () => {
        for (const [outcome, mutate] of [
          ['context_changed', ({ f }: any) => { f.document.URL = 'https://chatgpt.com/c/foreign'; }],
          ['context_changed', ({ f }: any) => { f.world.__computaModelOwner = 'foreign'; }],
          ['context_changed', ({ f }: any) => { f.world.__computaModelFirstPrompt += 'PRIVATE DRIFT'; }],
          ['context_changed', ({ f }: any) => { f.temporary.connected = false; }],
          ['context_changed', ({ f }: any) => { f.chatMode.values['aria-pressed'] = 'false'; f.workMode.values['aria-pressed'] = 'true'; }],
          ['node_changed', ({ f, root }: any) => replaceFirstRoot(f, root, f.userBody)],
        ] as [string, (stage: any) => void][]) {
          const stage = await collapsed();
          const outbound = stage.prompt.replace('\n\n' + markerLine, '\nUse schema\n\n' + markerLine);
          stage.f.world.__computaModelFirstPrompt = outbound;
          const rendered = outbound.replace('\n\n' + markerLine, '\n' + markerLine);
          stage.expand.onClick = () => { stage.f.userBody.text = rendered; mutate(stage); };
          const result = await stage.f.run('inspect', expansionInput); rejected(result);
          expect(JSON.parse(result.debugStructure)).toMatchObject({ textLength: rendered.length,
            markerFinalLine: true, expansionOutcome: outcome });
          expect(stage.f.world.__computaModelFirstProof).toBeUndefined(); expect(stage.expand.clicks).toBe(1);
          noSend(stage.f, stage.picker, stage.send);
        }
      });

      test('normalized display completion cannot bind a different selected model', async () => {
        const { f, picker, expand, send, prompt } = await collapsed();
        const outbound = prompt.replace('\n\n' + markerLine, '\nUse schema\n\n' + markerLine);
        f.world.__computaModelFirstPrompt = outbound;
        expand.onClick = () => { f.userBody.text = outbound.replace('\n\n' + markerLine, '\n' + markerLine); picker.selected(target); };
        const result = await f.run('inspect', { ...expansionInput, expectedModelChoice: choice(initial) });
        expect(result.error).toBe('model_mismatch'); expect(f.world.__computaModelFirstProof).toBeUndefined();
        expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('a rejected consumed claim cannot bind a later full body or grant cleanup authority', async () => {
        for (const fail of [
          ({ f, prompt }: any) => { f.userBody.text = 'foreign-prefix' + prompt.slice('foreign-prefix'.length); },
          () => { throw new Error('PRIVATE FAILED EXPANSION'); },
        ]) {
          const stage = await collapsed(); stage.expand.onClick = () => fail(stage);
          rejected(await stage.f.run('inspect', expansionInput));
          // A late site render must not turn a terminally rejected local claim
          // into ownership on either ordinary inspection or cleanup.
          stage.f.userBody.text = stage.prompt;
          for (const action of ['inspect', 'cleanup']) {
            const result = await stage.f.run(action, { ...expansionInput, allowFirstUserExpansion: false });
            rejected(result); expect(stage.f.world.__computaModelFirstProof).toBeUndefined();
          }
          expect(stage.expand.clicks).toBe(1); noSend(stage.f, stage.picker, stage.send);
        }
      });

      test('a timed-out consumed claim cannot bind a late completed body during inspection or cleanup', async () => {
        const { f, picker, expand, send, prompt } = await collapsed();
        let clicked!: () => void; const click = new Promise<void>(resolve => { clicked = resolve; });
        expand.onClick = () => clicked();
        const pending = f.run('inspect', expansionInput); await click; f.flush();
        rejected(await pending); f.userBody.text = prompt;
        for (const action of ['inspect', 'cleanup']) {
          const result = await f.run(action, expansionInput); rejected(result);
          expect(JSON.parse(result.debugStructure).expansionOutcome).toBe('timeout');
        }
        expect(f.world.__computaModelFirstProof).toBeUndefined(); expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });

      test('normalized display cannot bypass disabled controls, including changes during the model precheck', async () => {
        for (const duringAwait of [false, true]) {
          const { f, picker, expand, send, prompt } = await collapsed({ genericHeader: duringAwait });
          const outbound = prompt.replace('\n\n' + markerLine, '\nUse schema\n\n' + markerLine);
          f.world.__computaModelFirstPrompt = outbound;
          expand.onClick = () => { f.userBody.text = outbound.replace('\n\n' + markerLine, '\n' + markerLine); };
          if (duringAwait) {
            const click = picker.trigger.onClick; picker.trigger.onClick = () => { click(); expand.disabled = true; };
          } else expand.disabled = true;
          rejected(await f.run('inspect', expansionInput));
          expect(f.world.__computaModelFirstProof).toBeUndefined(); expect(expand.clicks).toBe(0); noSend(f, picker, send);
        }
      });

      test('a successful expansion awaiting first binding retains its exact full body and physical lineage on later reads', async () => {
        for (const drift of ['none', 'whitespace', 'root']) {
          const { f, picker, root, expand, send, prompt } = await collapsed();
          const outbound = prompt.replace('\n\n' + markerLine, '\nUse schema\n\n' + markerLine);
          const rendered = outbound.replace('\n\n' + markerLine, '\n' + markerLine);
          f.world.__computaModelFirstPrompt = outbound;
          expand.onClick = () => { f.userBody.text = rendered; };
          // Expansion succeeds, but a disallowed final model read prevents
          // first binding; a future read still owes the original full snapshot.
          expect((await f.run('inspect', { ...expansionInput, expectedModelChoice: choice(target) })).error).toBe('model_mismatch');
          expect(f.world.__computaModelFirstProof).toBeUndefined();
          expect(f.world.__computaModelFirstExpansion.outcome).toBe('expanded');
          if (drift === 'whitespace') f.userBody.text = rendered.replace('Use schema', 'Use  schema');
          if (drift === 'root') replaceFirstRoot(f, root, f.userBody);
          const later = await f.run('inspect', { ...expansionInput, expectedModelChoice: choice(initial) });
          if (drift === 'none') expect(later.firstUserVerified).toBe(true);
          else { rejected(later); expect(f.world.__computaModelFirstProof).toBeUndefined(); }
          expect(expand.clicks).toBe(1); noSend(f, picker, send);
        }
      });

      test('an offscreen control scrolls once and must become exposed before its single click', async () => {
        for (const expose of [true, false]) {
          const { f, picker, expand, send, prompt } = await collapsed(); let scrolled = 0;
          expand.getBoundingClientRect = () => ({ left: 0, top: scrolled ? 50 : -100, width: 100, height: 30 });
          expand.scrollIntoView = () => { scrolled++; if (expose) f.setHit(expand); };
          f.setHit(null); expand.onClick = () => { f.userBody.text = prompt; };
          const result = await f.run('inspect', expansionInput);
          expect(scrolled).toBe(1); expect(expand.clicks).toBe(expose ? 1 : 0);
          if (expose) expect(result.firstUserVerified).toBe(true); else rejected(result);
          noSend(f, picker, send);
        }
      });

      test('missing permission, first binding state, marker, prompt or verified model never authorize expansion', async () => {
        for (const [mutate, overrides] of [
          [() => {}, { allowFirstUserExpansion: false }], [() => {}, { allowFirstUserBinding: false }],
          [() => {}, { expectedFirstUserFingerprint: 'a'.repeat(64) }],
          [() => {}, { firstUserExpansionModelChoice: undefined }],
          [(f: any) => { f.world.__computaModelFirstProof = { marker: firstMarker, fingerprint: 'a'.repeat(64) }; }, {}],
          [(f: any) => { f.world.__computaModelFirstSubmitted = false; }, {}],
          [(f: any) => { f.world.__computaModelLastSubmissionCount = 1; }, {}],
          [(f: any) => { f.world.__computaModelFirstMarker = 'foreign'; }, {}],
          [(f: any) => { f.world.__computaModelFirstPrompt = 'PRIVATE DIFFERENT PROMPT\n\n' + markerLine; }, {}],
          [(f: any) => { f.world.__computaModelFirstPrompt = 'x'.repeat(180_001) + '\n\n' + markerLine; }, {}],
          [(f: any) => { f.userBody.text = 'PRIVATE WRONG BODY'; }, {}],
        ] as [(f: any) => void, Record<string, unknown>][]) {
          const { f, picker, expand, send, prompt } = await collapsed(); mutate(f);
          expand.onClick = () => { f.userBody.text = prompt; };
          rejected(await f.run('inspect', { ...expansionInput, ...overrides }));
          expect(expand.clicks).toBe(0); expect(f.world.__computaModelFirstExpansion).toBeUndefined(); noSend(f, picker, send);
        }
      });

      test('insert, submit, preparation, model reads, stop and cleanup never expand a first body', async () => {
        for (const action of ['prepare', 'insert', 'sendReady', 'submit', 'verifyModel', 'verifyProductMode', 'stop', 'cleanup']) {
          const { f, picker, expand, send } = await collapsed();
          rejected(await f.run(action, expansionInput));
          expect(expand.clicks).toBe(0); expect(f.world.__computaModelFirstExpansion).toBeUndefined(); noSend(f, picker, send);
        }
      });

      test('foreign product, temporary, route, identity and model contexts cannot expand', async () => {
        for (const [mutate, overrides] of [
          [(f: any) => { f.chatMode.values['aria-pressed'] = 'false'; f.workMode.values['aria-pressed'] = 'true'; }, {}],
          [(f: any) => { f.temporary.connected = false; }, {}],
          [() => {}, { expectedConversation: 'https://chatgpt.com/c/foreign' }],
          [() => {}, { expectedConversationIdentity: 'PRIVATE FOREIGN IDENTITY' }],
          [() => {}, { firstUserExpansionModelChoice: choice(target) }],
        ] as [(f: any) => void, Record<string, unknown>][]) {
          const { f, picker, expand, send } = await collapsed(); mutate(f);
          rejected(await f.run('inspect', { ...expansionInput, ...overrides }));
          expect(expand.clicks).toBe(0); expect(f.world.__computaModelFirstProof).toBeUndefined(); noSend(f, picker, send);
        }
      });

      test('ambiguous, disabled, hidden, disconnected, obstructed or nonlocal controls are never clicked', async () => {
        for (const mutate of [
          ({ root }: any) => root.append(new Node('BUTTON', { 'aria-label': 'Read more' })),
          ({ expand }: any) => { expand.disabled = true; },
          ({ expand }: any) => { expand.values['aria-disabled'] = 'true'; },
          ({ expand }: any) => { expand.values.hidden = ''; },
          ({ expand }: any) => { expand.values['aria-hidden'] = 'true'; },
          ({ expand }: any) => { expand.connected = false; },
          ({ expand }: any) => { expand.values['aria-label'] = 'PRIVATE OTHER CONTROL'; },
          ({ f }: any) => f.setHit(null),
          ({ expand }: any) => { expand.tagName = 'SUMMARY'; },
          ({ f, root, expand }: any) => { root.children = root.children.filter((node: any) => node !== expand); f.body.append(expand); },
        ]) {
          const stage = await collapsed(); mutate(stage);
          rejected(await stage.f.run('inspect', expansionInput)); expect(stage.expand.clicks).toBe(0);
          expect(stage.f.world.__computaModelFirstProof).toBeUndefined(); noSend(stage.f, stage.picker, stage.send);
        }
      });

      test('ignored expansion times out once and cannot be replayed by a second inspection', async () => {
        const { f, picker, expand, send } = await collapsed();
        let dispatched!: () => void; const click = new Promise<void>(resolve => { dispatched = resolve; });
        expand.onClick = () => dispatched();
        const pending = f.run('inspect', expansionInput); await click; f.flush();
        const timedOut = await pending; rejected(timedOut);
        expect(JSON.parse(timedOut.debugStructure).expansionOutcome).toBe('timeout');
        const repeated = await f.run('inspect', expansionInput); rejected(repeated);
        expect(JSON.parse(repeated.debugStructure).expansionOutcome).toBe('timeout');
        expect(expand.clicks).toBe(1); expect(f.world.__computaModelFirstProof).toBeUndefined(); noSend(f, picker, send);
      });

      test('document, owner, count, body, prompt and mode drift during expansion retain the original rejection', async () => {
        for (const [outcome, mutate] of [
          ['context_changed', ({ f }: any) => { f.document.URL = 'https://chatgpt.com/c/foreign'; }],
          ['context_changed', ({ f }: any) => { f.world.__computaModelOwner = 'foreign'; }],
          ['context_changed', ({ f }: any) => f.appendUser('PRIVATE SECOND MESSAGE')],
          ['node_changed', ({ f, root }: any) => replaceFirstRoot(f, root, f.userBody)],
          ['context_changed', ({ f }: any) => { f.world.__computaModelFirstPrompt += 'PRIVATE DRIFT'; }],
          ['context_changed', ({ f }: any) => { f.temporary.connected = false; }],
          ['context_changed', ({ f }: any) => { f.chatMode.values['aria-pressed'] = 'false'; f.workMode.values['aria-pressed'] = 'true'; }],
          ['text_mismatch', ({ f }: any) => { f.userBody.text = 'PRIVATE DIFFERENT COMPLETE BODY\n\n' + markerLine; }],
        ] as [string, (stage: any) => void][]) {
          const stage = await collapsed();
          let dispatched!: () => void; const click = new Promise<void>(resolve => { dispatched = resolve; });
          stage.expand.onClick = () => dispatched();
          const pending = stage.f.run('inspect', expansionInput); await click;
          stage.f.userBody.text = stage.prompt; mutate(stage); notify(stage.f);
          const result = await pending; rejected(result); expect(stage.expand.clicks).toBe(1);
          expect(JSON.parse(result.debugStructure).expansionOutcome).toBe(outcome);
          expect(stage.f.world.__computaModelFirstProof).toBeUndefined(); noSend(stage.f, stage.picker, stage.send);
        }
      });

      test('rejected expansion preserves finite model and context causes without admitting clicks or another Send', async () => {
        for (const condition of ['unavailable', 'mismatch', 'owner', 'route', 'product']) {
          const { f, picker, expand, send, prompt } = await collapsed();
          expect(f.world.__computaModelFirstSubmitted).toBe(true); expect(f.world.__computaModelLastSubmissionCount).toBe(0);
          const owner = f.world.__computaModelOwner, url = f.document.URL;
          if (condition === 'unavailable') picker.trigger.disabled = true;
          else if (condition === 'mismatch') picker.selected('High');
          else {
            const open = picker.trigger.onClick;
            picker.trigger.onClick = () => {
              open();
              if (condition === 'owner') f.world.__computaModelOwner = 'PRIVATE FOREIGN OWNER';
              else if (condition === 'route') f.document.URL += '&PRIVATE_ROUTE=1';
              else { f.workMode.values['aria-pressed'] = 'true'; f.chatMode.values['aria-pressed'] = 'false'; }
            };
          }
          const result = await f.run('inspect', expansionInput); rejected(result);
          const diagnostic = JSON.parse(result.debugStructure);
          expect(diagnostic).toMatchObject({ reason: 'marker_not_final', scope: 'marker_validation' });
          if (condition === 'product') {
            expect(diagnostic).toMatchObject({ expansionOutcome: 'context_changed', expansionContextFailure: 'product' });
            expect(diagnostic.expansionModelError).toBeUndefined(); expect(result.modelDiagnostic).toBeUndefined();
          } else {
            expect(diagnostic).toMatchObject({ expansionOutcome: 'model_unverified', expansionModelError:
              condition === 'unavailable' ? 'model_unverified' : condition === 'mismatch' ? 'model_mismatch' : 'document_changed' });
            expect(result.modelDiagnostic).toMatchObject({ kind: 'model_picker_structure', provider: 'chatgpt',
              readContext: { scope: 'action_precheck', action: 'inspect' } });
            expect(JSON.stringify(result.modelDiagnostic).length).toBeLessThanOrEqual(8_192);
          }
          const serialized = JSON.stringify(result);
          for (const value of ['PRIVATE', prompt, url, owner, firstMarker]) expect(serialized).not.toContain(value);
          expect(expand.clicks).toBe(0); expect(f.world.__computaModelFirstProof).toBeUndefined(); noSend(f, picker, send);
          if (['unavailable', 'mismatch'].includes(condition)) {
            picker.trigger.disabled = false; picker.selected('Medium');
            const repeated = await f.run('inspect', expansionInput); rejected(repeated);
            expect(JSON.parse(repeated.debugStructure).expansionModelError).toBe(diagnostic.expansionModelError);
            expect(repeated.modelDiagnostic).toEqual(result.modelDiagnostic);
            expect(expand.clicks).toBe(0); noSend(f, picker, send);
          }
        }
      });

      test('context drift during the pre-expansion model await prevents even the display click', async () => {
        const { f, picker, expand, send } = await collapsed({ genericHeader: true });
        const click = picker.trigger.onClick; let changed = false;
        picker.trigger.onClick = () => { click(); if (!changed) { changed = true; f.userBody.text += 'PRIVATE DRIFT'; } };
        rejected(await f.run('inspect', expansionInput));
        expect(expand.clicks).toBe(0); expect(f.world.__computaModelFirstProof).toBeUndefined(); noSend(f, picker, send);
      });

      test('a recognized control in an adjacent foreign card is diagnostic-only and cannot receive expansion authority', async () => {
        const { f, picker, root, expand, send } = await collapsed();
        const parent = root.parentElement, wrapper = new Node('DIV'), foreign = new Node('DIV');
        parent.children = parent.children.filter((node: any) => node !== root);
        root.children = root.children.filter((node: any) => node !== expand); foreign.append(expand);
        wrapper.append(root, foreign); parent.append(wrapper);
        const result = await f.run('inspect', expansionInput); rejected(result);
        expect(JSON.parse(result.debugStructure)).toMatchObject({ scopedExpandControlCount: 1, expansionOutcome: 'unavailable' });
        expect(expand.clicks).toBe(0); noSend(f, picker, send);
      });

      test('a failed dispatch consumes its claim and a later inspection cannot click again', async () => {
        const { f, picker, expand, send } = await collapsed();
        expand.onClick = () => { throw new Error('PRIVATE CONTROL FAILURE'); };
        const first = await f.run('inspect', expansionInput); rejected(first);
        expect(JSON.parse(first.debugStructure).expansionOutcome).toBe('failed');
        rejected(await f.run('inspect', expansionInput)); expect(expand.clicks).toBe(1); noSend(f, picker, send);
      });
    });

    if (provider === 'chatgpt') describe('finite first-user ownership diagnostics', () => {
      const failure = (result: any, reason: string, scope: string, action = 'inspect') => {
        expect(result).toMatchObject({ error: 'conversation_changed', detail: 'first_user_message' });
        const diagnostic = JSON.parse(result.debugStructure);
        expect(diagnostic).toMatchObject({ kind: 'first_user_structure', provider: 'chatgpt', reason, scope, action });
        expect(diagnostic.root.classes).toEqual([]); expect(diagnostic.body.classes).toEqual([]);
        expect(diagnostic.descendants).toBeUndefined();
        expect(result.debugStructure.length).toBeLessThanOrEqual(8192);
        return diagnostic;
      };
      const noMutation = (f: any, picker: any) => {
        expect(f.composer.textContent).toBe(''); expect(f.composer.events).toHaveLength(0);
        expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
      };
      for (const [reason, mutate, overrides] of [
        ['marker_invalid', (f: any) => { f.world.__computaModelFirstSubmitted = false; }, { expectedFirstUserMarker: 'PRIVATE INVALID MARKER' }],
        ['submission_unclaimed', (f: any) => { f.world.__computaModelFirstSubmitted = false; f.world.__computaModelFirstMarker = 'foreign'; }, {}],
        ['marker_mismatch', (f: any) => { f.world.__computaModelFirstMarker = 'foreign'; f.userBody.text = ''; }, {}],
        ['body_limit', (f: any) => { f.userBody.text = 'x'.repeat(180_201); }, {}],
        ['marker_not_final', (f: any) => { f.userBody.text = 'Synthetic\n' + markerLine + '\nTrailing control'; }, {}],
        ['marker_duplicate', (f: any) => { f.userBody.text = 'Synthetic\n' + markerLine + '\n' + markerLine; }, {}],
        ['body_empty', (f: any) => { f.userBody.text = markerLine; }, {}],
      ] as [string, (f: any) => void, Record<string, unknown>][]) {
        test(`marker/body rejection retains ${reason} precedence without editor mutation`, async () => {
          const { f, picker } = setup(true); mutate(f);
          failure(await f.run('inspect', overrides), reason, 'marker_validation');
          expect(f.world.__computaModelFirstProof).toBeUndefined(); noMutation(f, picker);
        });
      }

      for (const reason of ['marker_mismatch', 'pinned_fingerprint', 'native_fingerprint']) {
        test(`private/native pin rejection identifies ${reason} without exposing pins`, async () => {
          const { f, picker } = setup(true);
          const first = await f.run('inspect');
          const overrides: Record<string, unknown> = {};
          if (reason === 'marker_mismatch') f.world.__computaModelFirstProof.marker = 'PRIVATE PIN MARKER';
          if (reason === 'pinned_fingerprint') f.world.__computaModelFirstProof.fingerprint = '0'.repeat(64);
          if (reason === 'native_fingerprint') overrides.expectedFirstUserFingerprint = 'f'.repeat(64);
          const result = await f.run('inspect', overrides), diagnostic = failure(result, reason, 'binding');
          expect(diagnostic.privatePinPresent).toBe(true); expect(diagnostic.expectedFingerprintPresent).toBe(true);
          expect(diagnostic.pinnedFingerprintMatch).toBe(reason !== 'pinned_fingerprint');
          expect(diagnostic.nativeFingerprintMatch).toBe(reason !== 'native_fingerprint');
          expect(result.debugStructure).not.toContain(first.firstUserFingerprint);
          expect(result.debugStructure).not.toContain('PRIVATE PIN MARKER'); noMutation(f, picker);
        });
      }

      test('an already-present unbound first bubble binds only through the pending first inspect', async () => {
        for (const action of ['verifyModel', 'prepare', 'inspect']) {
          const { f, picker } = setup(true);
          const result = await f.run(action, { expectedUserCounts: [0, 1], expectedModelChoice: choice(initial),
            ...(action === 'inspect' ? { allowFirstUserBinding: false } : {}) });
          expect(failure(result, 'binding_not_authorized', 'binding', action)).toMatchObject({ privatePinPresent: false,
            expectedFingerprintPresent: false, allowFirstUserBinding: action !== 'inspect' });
          expect(f.world.__computaModelFirstProof).toBeUndefined(); noMutation(f, picker);
        }
        const { f, picker } = setup(true);
        const first = await f.run('inspect', { expectedUserCounts: [0, 1], expectedModelChoice: choice(initial) });
        expect(first.firstUserVerified).toBe(true);
        expect(JSON.parse(first.firstUserDebugStructure)).toMatchObject({ kind: 'first_user_structure', reason: 'first_bound',
          scope: 'binding', action: 'inspect', privatePinPresent: true, expectedFingerprintPresent: false });
        const pendingPin = await f.run('inspect', { expectedUserCounts: [0, 1], expectedFirstUserFingerprint: undefined,
          allowFirstUserBinding: true, expectedModelChoice: choice(initial) });
        expect(pendingPin.firstUserFingerprint).toBe(first.firstUserFingerprint);
        expect(pendingPin.firstUserVerified).toBe(true);
        // An outer inspect can establish the JS pin before a nested native
        // recheck adopts it. That eligible recheck must carry the same finite
        // binding diagnostic; native's existing gate logs it exactly once.
        expect(typeof pendingPin.firstUserDebugStructure).toBe('string');
        expect(JSON.parse(pendingPin.firstUserDebugStructure)).toMatchObject({ kind: 'first_user_structure', reason: 'first_bound',
          scope: 'binding', action: 'inspect', privatePinPresent: true, expectedFingerprintPresent: false,
          allowFirstUserBinding: true, pinnedFingerprintMatch: true });
        const bound = await f.run('inspect', { expectedUserCounts: [1], expectedModelChoice: choice(initial) });
        expect(bound.firstUserVerified).toBe(true); expect(bound.firstUserDebugStructure).toBeUndefined();
        expect(JSON.parse(bound.debugStructure)).toMatchObject({ articleUsers: 1, articleAssistants: 1 });
        noMutation(f, picker);
      });

      test('missing first message reports absence independently of a present expected fingerprint', async () => {
        const { f, picker } = setup(false);
        const result = await f.run('inspect', { expectedFirstUserFingerprint: 'a'.repeat(64) });
        expect(failure(result, 'first_missing', 'first_missing')).toMatchObject({ userCount: 0,
          root: { tag: 'none' }, body: { tag: 'none' }, privatePinPresent: false, expectedFingerprintPresent: true });
        expect(result.debugStructure).not.toContain('a'.repeat(64)); noMutation(f, picker);
      });

      for (const scope of ['digest', 'model_precheck', 'action_final_guard']) {
        test(`first-body drift reports the ${scope} rejection boundary`, async () => {
          const { f, picker } = setup(true, { genericHeader: true });
          if (scope === 'digest') f.onDigest(() => { f.userBody.text += ' PRIVATE DIGEST DRIFT'; });
          else {
            await f.run('inspect', { expectedModelChoice: choice(initial) });
            const click = picker.trigger.onClick; let opens = 0;
            picker.trigger.onClick = () => {
              const opening = picker.menu.values.hidden !== undefined; click();
              if (opening && ++opens === (scope === 'model_precheck' ? 1 : 2)) f.userBody.text += ' PRIVATE MODEL DRIFT';
            };
          }
          const result = await f.run('inspect', { expectedModelChoice: choice(initial) });
          const diagnostic = failure(result, scope === 'digest' ? 'snapshot_before_action' : 'snapshot_after_action', scope);
          expect(diagnostic.snapshot).toEqual({ rootSame: true, bodySame: true, bodyConnected: true, textSame: false,
            countSame: true, urlSame: true, originSame: true, ownerSame: true });
          expect(result.debugStructure).not.toContain('PRIVATE'); noMutation(f, picker);
        });
      }

      test('replacement after private pin but before native binding remains a strict rejection', async () => {
        const { f, picker } = setup(true, { genericHeader: true });
        await f.run('inspect', { expectedModelChoice: choice(initial) });
        const root = firstRoot(f), body = f.userBody, pin = f.world.__computaModelFirstProof;
        const click = picker.trigger.onClick; let replaced = false;
        picker.trigger.onClick = () => {
          const opening = picker.menu.values.hidden !== undefined; click();
          if (opening && !replaced) { replaced = true; replaceFirstRoot(f, root, body); }
        };
        const result = await f.run('inspect', { expectedModelChoice: choice(initial),
          expectedFirstUserFingerprint: undefined, allowFirstUserBinding: true });
        expect(failure(result, 'snapshot_after_action', 'model_precheck')).toMatchObject({ privatePinPresent: true,
          expectedFingerprintPresent: false, snapshot: { rootSame: false, bodySame: false, bodyConnected: false } });
        expect(f.world.__computaModelFirstProof).toBe(pin); noMutation(f, picker);
      });

      test('outbound first insertion and submission failures expose finite predicate booleans only', async () => {
        for (const action of ['insert', 'submit']) for (const cause of action === 'insert' ? ['submitted', 'marker', 'suffix'] : ['submitted', 'prompt', 'suffix']) {
          const { f, picker } = setup(false), send = new Node('BUTTON', { 'data-testid': 'send-button' });
          f.body.append(send);
          const prompt = 'PRIVATE OUTBOUND PROMPT\n\n' + markerLine + (cause === 'suffix' ? '\nPRIVATE TAIL' : '');
          if (action === 'submit') { f.composer.text = prompt; f.world.__computaModelFirstPrompt = cause === 'prompt' ? 'PRIVATE OTHER PROMPT' : prompt; }
          if (cause === 'submitted') f.world.__computaModelFirstSubmitted = true;
          const result = await f.run(action, { prompt, ...(cause === 'marker' ? { expectedFirstUserMarker: 'PRIVATE INVALID MARKER' } : {}) });
          const diagnostic = failure(result, action === 'insert' ? 'first_insert' : 'first_submit', action === 'insert' ? 'first_insert' : 'first_submit', action);
          expect(diagnostic.submitted).toBe(cause === 'submitted'); expect(diagnostic.markerValid).toBe(cause !== 'marker');
          expect(diagnostic.firstPromptPresent).toBe(action === 'submit');
          expect(diagnostic.firstPromptMatches).toBe(action === 'submit' && cause !== 'prompt');
          expect(result.debugStructure).not.toContain('PRIVATE'); expect(result.debugStructure).not.toContain(firstMarker);
          expect(f.composer.textContent).toBe(action === 'submit' ? prompt : '');
          expect(f.composer.events).toHaveLength(0); expect(send.clicks).toBe(0);
          expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
        }
      });

      test('whole-article body fallback reports control-suffix rejection without changing selectors', async () => {
        const { f, picker } = setup(true), root = firstRoot(f);
        f.userBody.values = { 'data-user-message-bubble': '' };
        const result = await f.run('inspect');
        expect(failure(result, 'marker_not_final', 'marker_validation')).toMatchObject({ userCount: 1,
          root: { tag: 'article' }, body: { tag: 'article' }, controlDescendants: 1, markerFinalLine: false });
        expect(root.querySelector('[data-user-message-bubble]')).toBe(f.userBody);
        expect(f.world.__computaModelFirstProof).toBeUndefined(); noMutation(f, picker);
      });

      for (const kind of ['hidden_tail', 'wrong_body', 'clipped_body']) {
        test(`bounded alternate-body evidence distinguishes ${kind} without admitting or expanding it`, async () => {
          const { f, picker } = setup(true), root = firstRoot(f);
          const prompt = 'PRIVATE FULL PROMPT\n' + 'x'.repeat(14_000) + '\n\n' + markerLine;
          const rendered = kind === 'wrong_body' ? 'PRIVATE WRONG BODY\n' + 'z'.repeat(10_221) : prompt.slice(0, 10_240);
          f.world.__computaModelFirstPrompt = prompt;
          f.userBody.text = kind === 'hidden_tail' ? prompt : rendered;
          Object.defineProperty(f.userBody, 'innerText', { configurable: true, get: () => rendered });
          if (kind === 'wrong_body') root.append(new Node('DIV', { 'data-user-message-bubble': '' }, prompt));
          const expand = new Node('BUTTON', { 'aria-label': 'Show more' }, 'PRIVATE CONTROL CONTENT'); root.append(expand);
          const result = await f.run('inspect'), diagnostic = failure(result, 'marker_not_final', 'marker_validation');
          expect(diagnostic).toMatchObject({ bodySelection: 'whitespace_pre_wrap', textLength: rendered.length,
            bodyInnerTextLength: rendered.length, firstPromptLength: prompt.length, firstPromptAnalyzed: true,
            bodyTextContentAnalyzed: true, rootRenderedAnalyzed: true, rootTextContentAnalyzed: true,
            markerOccurrences: 0, bodyTextContentMarkerOccurrences: kind === 'hidden_tail' ? 1 : 0,
            bodyTextContentMarkerFinalLine: kind === 'hidden_tail',
            rootTextContentMarkerOccurrences: kind === 'clipped_body' ? 0 : 1,
            rootRenderedMarkerOccurrences: kind === 'clipped_body' ? 0 : 1,
            renderedPrefixOfFirstPrompt: kind !== 'wrong_body', scopedExpandControlCount: 1 });
          expect(diagnostic.bodyTextContentLength).toBe(kind === 'hidden_tail' ? prompt.length : rendered.length);
          expect(result.debugStructure).not.toContain('PRIVATE'); expect(result.debugStructure).not.toContain(firstMarker);
          expect(expand.clicks).toBe(0); expect(f.world.__computaModelFirstProof).toBeUndefined(); noMutation(f, picker);
        });
      }

      test('body selection diagnostics report existing selector precedence without changing it', async () => {
        for (const [selection, attributes] of [
          ['markdown_user_message', { 'data-markdown-text-style': 'user-message', class: 'whitespace-pre-wrap', 'data-message-author-role': 'user' }],
          ['whitespace_pre_wrap', { class: 'whitespace-pre-wrap', 'data-message-author-role': 'user' }],
          ['author_user', { 'data-message-author-role': 'user' }],
          ['root_fallback', { 'data-user-message-bubble': '' }],
        ] as [string, Record<string, string>][]) {
          const { f, picker } = setup(true); f.userBody.values = attributes;
          const result = await f.run('inspect', { expectedFirstUserMarker: 'invalid' });
          expect(failure(result, 'marker_invalid', 'marker_validation').bodySelection).toBe(selection);
          noMutation(f, picker);
        }
      });

      test('expand-control counts remain exact, physical, uniquely scoped and notification-only', async () => {
        for (const shared of [false, true]) {
          const { f, picker } = setup(true), root = firstRoot(f), parent = root.parentElement;
          const local = new Node('DIV'), known = ['Show more', 'View more', 'Read more', 'Expand']
            .map(label => new Node('BUTTON', { 'aria-label': label }, 'PRIVATE CONTROL CONTENT'));
          parent.children = parent.children.filter((node: any) => node !== root);
          local.append(root, ...known); parent.append(local);
          if (shared) local.append(new Node('ARTICLE', { 'data-turn': 'user' }, 'PRIVATE SIBLING MESSAGE'));
          const hidden = new Node('BUTTON', { 'aria-label': 'Show more', hidden: '' });
          const disconnected = new Node('BUTTON', { 'aria-label': 'View more' }); disconnected.connected = false;
          const arbitrary = new Node('BUTTON', { 'aria-label': 'PRIVATE LABEL Show more' });
          const outside = new Node('BUTTON', { 'aria-label': 'Read more' });
          root.append(hidden, disconnected, arbitrary); f.body.append(outside);
          const result = await f.run('inspect', { expectedFirstUserMarker: 'invalid', expectedUserCounts: [shared ? 2 : 1] });
          expect(failure(result, 'marker_invalid', 'marker_validation').scopedExpandControlCount).toBe(shared ? 0 : 4);
          expect([...known, hidden, disconnected, arbitrary, outside].every(control => control.clicks === 0)).toBe(true);
          expect(result.debugStructure).not.toContain('PRIVATE'); noMutation(f, picker);
        }
      });

      test('expand-control observation does not extend into composer or navigation wrappers', async () => {
        for (const [tag, attributes, wrapperRole] of [
          ['FORM', {}, ''], ['TEXTAREA', {}, ''], ['DIV', { contenteditable: 'true' }, ''],
          ['NAV', {}, ''], ['ASIDE', {}, ''], ['DIV', { role: 'navigation' }, ''],
          ['DIV', { role: 'complementary' }, ''], ['DIV', {}, 'main'],
          ['DIV', {}, 'navigation'], ['DIV', {}, 'complementary'],
        ] as [string, Record<string, string>, string][]) {
          const { f, picker } = setup(true), root = firstRoot(f), parent = root.parentElement;
          const wider = new Node('DIV', wrapperRole ? { role: wrapperRole } : {});
          const inside = new Node('BUTTON', { 'aria-label': 'Show more' });
          const outside = new Node('BUTTON', { 'aria-label': 'Read more' });
          root.append(inside); parent.children = parent.children.filter((node: any) => node !== root);
          wider.append(root, new Node(tag, attributes), outside); parent.append(wider);
          const result = await f.run('inspect', { expectedFirstUserMarker: 'invalid' });
          expect(failure(result, 'marker_invalid', 'marker_validation').scopedExpandControlCount).toBe(1);
          expect(inside.clicks + outside.clicks).toBe(0); noMutation(f, picker);
        }
      });

      test('oversized alternate text is counted with a sentinel but never analyzed as absent marker evidence', async () => {
        const { f, picker } = setup(true), root = firstRoot(f);
        const oversized = 'PRIVATE OVERSIZED TEXT ' + 'x'.repeat(220_001) + '\n' + markerLine;
        Object.defineProperty(f.userBody, 'innerText', { get: () => 'PRIVATE CLIPPED BODY' });
        Object.defineProperty(f.userBody, 'textContent', { get: () => oversized });
        Object.defineProperty(root, 'innerText', { get: () => oversized });
        Object.defineProperty(root, 'textContent', { get: () => oversized });
        f.world.__computaModelFirstPrompt = oversized;
        const result = await f.run('inspect'), diagnostic = failure(result, 'marker_not_final', 'marker_validation');
        expect(diagnostic).toMatchObject({ bodyTextContentLength: 220_001, rootRenderedTextLength: 220_001,
          rootTextContentLength: 220_001, firstPromptLength: 220_001, bodyTextContentAnalyzed: false,
          rootRenderedAnalyzed: false, rootTextContentAnalyzed: false, firstPromptAnalyzed: false });
        for (const prefix of ['bodyTextContent', 'rootRendered', 'rootTextContent']) {
          expect(diagnostic[prefix + 'MarkerOccurrences']).toBeUndefined(); expect(diagnostic[prefix + 'MarkerFinalLine']).toBeUndefined();
        }
        expect(diagnostic.renderedPrefixOfFirstPrompt).toBeUndefined();
        expect(result.debugStructure).not.toContain('PRIVATE'); expect(result.debugStructure).not.toContain(firstMarker); noMutation(f, picker);
      });

      test('alternate diagnostic property failures cannot obscure the original first-user rejection', async () => {
        const { f, picker } = setup(true);
        Object.defineProperty(f.userBody, 'innerText', { get: () => 'PRIVATE CLIPPED BODY' });
        Object.defineProperty(f.userBody, 'textContent', { get: () => { throw new Error('PRIVATE ALTERNATE FAILURE'); } });
        const result = await f.run('inspect'), diagnostic = failure(result, 'marker_not_final', 'marker_validation');
        expect(diagnostic.bodySelection).toBeUndefined();
        expect(result.debugStructure).not.toContain('PRIVATE'); noMutation(f, picker);
      });

      test('poisoned content and metadata never escape the finite diagnostic projection', async () => {
        const { f } = setup(true), root = firstRoot(f);
        // Bootstrap the normal product owner before poisoning the diagnostic
        // inputs, while deliberately leaving first-message proof unbound.
        await f.run('inspect', { expectedFirstUserMarker: 'invalid' });
        root.values = { 'data-message-author-role': 'user', id: 'PRIVATE ROOT ID', class: 'PRIVATE ROOT CLASS', 'data-private': 'PRIVATE ATTRIBUTE' };
        root.tagName = 'PRIVATE-TAG-CANARY';
        f.userBody.values = { class: 'whitespace-pre-wrap PRIVATE BODY CLASS', id: 'PRIVATE BODY ID' };
        f.userBody.text = 'PRIVATE PROMPT AND REPLY';
        f.document.URL += '&PRIVATE_URL_CANARY=secret';
        f.world.__computaModelFirstMarker = 'PRIVATE GLOBAL MARKER';
        f.world.__computaModelOwner = 'PRIVATE OWNER TOKEN';
        f.world.__computaModelFirstPrompt = 'PRIVATE STORED PROMPT';
        f.world.__computaModelFirstProof = { marker: 'PRIVATE PIN MARKER', fingerprint: 'PRIVATE PIN HASH' };
        const result = await f.run('inspect', { ownerToken: 'PRIVATE OWNER TOKEN', expectedFirstUserMarker: 'PRIVATE INPUT MARKER',
          expectedFirstUserFingerprint: 'PRIVATE NATIVE HASH', prompt: 'PRIVATE OUTBOUND PROMPT', unknown: 'PRIVATE UNKNOWN' });
        expect(failure(result, 'marker_invalid', 'marker_validation').root).toEqual({ tag: 'other', classes: [] });
        expect(result.debugStructure).not.toContain('PRIVATE'); expect(result.debugStructure).not.toContain(firstMarker);
        const allowed = new Set(['kind', 'provider', 'reason', 'scope', 'action', 'userCount', 'root', 'body', 'textLength',
          'lineCount', 'markerFinalLine', 'markerOccurrences', 'controlDescendants', 'submitted', 'markerMatches',
          'markerValid', 'allowFirstUserBinding', 'allowFirstUserExpansion', 'allowBoundFirstUserExpansion', 'allowProvisionalFirstUserExpansion',
          'boundRootSame', 'boundBodySame', 'boundOldRootConnected', 'boundOldBodyConnected', 'boundNativePinMatches',
          'initialExpansionSucceeded', 'initialExpansionCanonicalMatches', 'initialExpansionRootSame', 'initialExpansionBodySame',
          'initialExpansionOldRootConnected', 'initialExpansionOldBodyConnected', 'initialExpansionDeadlineLive', 'recoveryLifecycle',
          'privatePinPresent', 'expectedFingerprintPresent', 'bodySelection',
          'bodyInnerTextLength', 'bodyTextContentLength', 'rootRenderedTextLength', 'rootTextContentLength', 'firstPromptLength',
          'bodyTextContentAnalyzed', 'rootRenderedAnalyzed', 'rootTextContentAnalyzed', 'firstPromptAnalyzed',
          'bodyTextContentMarkerOccurrences', 'rootRenderedMarkerOccurrences', 'rootTextContentMarkerOccurrences',
          'bodyTextContentMarkerFinalLine', 'rootRenderedMarkerFinalLine', 'rootTextContentMarkerFinalLine',
          'renderedPrefixOfFirstPrompt', 'scopedExpandControlCount', 'expansionOutcome', 'expansionContextFailure',
          'productProofFailure', 'productMutationRelevantCount', 'productMutationIgnoredCount', 'productMutationHistogram',
          'expansionTextAnalyzed', 'expansionClicked', 'expansionExactPrefixMatches', 'expansionASCIIPrefixMatches',
          'expansionASCIIPromptMatches', 'expansionASCIIRenderedLength', 'expansionASCIIPrefixLength', 'expansionASCIIPromptLength',
          'expansionUnicodeSpaceCount', 'expansionExpectedUnicodeSpaceCount', 'expansionFormatCount', 'expansionExpectedFormatCount',
          'expansionFirstMismatchClass', 'expansionFirstMismatchOffset', 'expansionAdmissionFailure']);
        expect(Object.keys(JSON.parse(result.debugStructure)).every(key => allowed.has(key))).toBe(true);
        const lifecycle = JSON.parse(result.debugStructure).recoveryLifecycle;
        expect(Object.keys(lifecycle).sort()).toEqual(['path', 'present', 'verified', 'initialRoute', 'remount', 'provisional', 'outcome',
          'finalizationStage', 'finalizationError', 'urlWitness', 'urlDiscard', 'pendingMatches', 'lastVerifiedMatches',
          'recordPhase', 'contextStateMatches', 'leaseCurrent', 'urlChanged'].sort());
        expect(lifecycle).toMatchObject({ path: 'other', present: false, verified: false, initialRoute: false, remount: false, provisional: false,
          outcome: 'none', finalizationStage: 'not_reached', finalizationError: 'not_returned', recordPhase: 'none' });
        for (const key of ['present', 'verified', 'initialRoute', 'remount', 'provisional', 'urlWitness', 'urlDiscard', 'pendingMatches',
          'lastVerifiedMatches', 'contextStateMatches', 'leaseCurrent', 'urlChanged']) expect(typeof lifecycle[key]).toBe('boolean');
        const admission = JSON.parse(result.debugStructure).expansionAdmissionFailure;
        if (admission !== undefined) expect(['suppressed', 'action', 'binding', 'native_pin', 'private_pin', 'claim_spent',
          'user_count', 'submission', 'submission_count', 'marker', 'prompt', 'model_choice', 'text_prefix',
          'frame', 'provider', 'origin', 'owner', 'product', 'temporary', 'root', 'body',
          'conversation_route', 'conversation_identity', 'url']).toContain(admission);
      });

      test('diagnostic construction failure or unknown action retains the original ownership error', async () => {
        for (const broken of ['projection', 'action']) {
          const { f, picker } = setup(true);
          if (broken === 'projection') {
            const query = f.userBody.querySelectorAll.bind(f.userBody);
            f.userBody.querySelectorAll = (selector: string) => {
              if (selector === 'button, [role="button"]') throw new Error('PRIVATE DIAGNOSTIC FAILURE');
              return query(selector);
            };
          }
          const result = await f.run(broken === 'action' ? 'PRIVATE UNKNOWN ACTION' : 'inspect', { expectedFirstUserMarker: 'invalid' });
          expect(result).toEqual({ error: 'conversation_changed', detail: 'first_user_message' }); noMutation(f, picker);
        }
      });
    });

    if (provider === 'claude') test('Claude first-user diagnostics distinguish model-read body drift without private text', async () => {
      const { f, picker } = setup(true, { genericHeader: true });
      await f.run('inspect', { expectedUserCounts: [1], expectedModelChoice: choice(initial) });
      const body = f.userBody, click = picker.trigger.onClick; let changed = false;
      picker.trigger.onClick = () => { click(); if (!changed) { changed = true; body.text += ' PRIVATE BODY CHANGE'; } };
      const result = await f.run('inspect', { expectedUserCounts: [1], expectedModelChoice: choice(initial) });
      expect(result).toMatchObject({ error: 'conversation_changed', detail: 'first_user_message' });
      expect(JSON.parse(result.debugStructure)).toMatchObject({ kind: 'first_user_structure', provider: 'claude',
        root: { tag: 'div', classes: [] }, body: { tag: 'div', classes: [] }, controlDescendants: 0,
        snapshot: { rootSame: true, bodySame: true, bodyConnected: true, textSame: false, identitySame: true, countSame: true,
          urlSame: true, originSame: true, ownerSame: true } });
      expect(Number.isInteger(JSON.parse(result.debugStructure).lineCount)).toBe(true);
      expect(result.debugStructure).not.toContain('PRIVATE'); expect(result.debugStructure).not.toContain(firstMarker);
      expect(result.debugStructure.length).toBeLessThanOrEqual(8192);
    });

    test('generic closed headers freshly read checked family radios after portal unmount', async () => {
      const { f, picker } = setup(false, { genericHeader: true, unmountMenus: true });
      const result = await advance(f, 'selectModel', { modelChoice: choice(target) });
      expect(result).toMatchObject({ selected: true, modelEvidence: { selected: choice(target), source: selectionSource } });
      expect(picker.menu.isConnected).toBe(false);
      const selected = picker.options.find((option: any) => option.children[0].text === target);
      expect(selected.clicks).toBe(1);
      for (let i = 0; i < 3; i++) {
        const proof = await f.run('verifyModel', { expectedModelChoice: choice(target) });
        expect(proof.modelEvidence).toMatchObject({ selected: choice(target), source: selectionSource });
        expect(picker.menu.isConnected).toBe(false);
      }
      expect(selected.clicks).toBe(1);
      picker.selected(initial);
      expect(await f.run('verifyModel', { expectedModelChoice: choice(target) })).toMatchObject({ error: 'model_mismatch' });
      expect(selected.clicks).toBe(1);
    });

    test('failed picker reads expose only finite scope and selection flags', async () => {
      const { f, picker } = setup(false, { genericHeader: true, unmountMenus: true });
      f.world.__computaModelSelection = { clicked: 'PRIVATE_CLICK_VALUE', settled: 'PRIVATE_SETTLE_VALUE',
        completed: 'PRIVATE_COMPLETE_VALUE', arbitrary: 'PRIVATE_UNRECOGNIZED_FIELD' };
      picker.trigger.onClick = () => {};
      const observing = f.run('verifyModel', { expectedModelChoice: choice(initial) });
      if (provider === 'chatgpt') {
        // Its bootstrap and final guard settle before the inert fixture timer
        // is registered. Expire that one existing 1,800ms deadline explicitly.
        for (let tick = 0; tick < 40; tick++) await Promise.resolve();
        await new Promise(resolve => setImmediate(resolve));
        for (let tick = 0; tick < 40; tick++) await Promise.resolve();
        f.advanceTime(1_801); f.flush();
        for (let tick = 0; tick < 40; tick++) await Promise.resolve();
        f.flush();
      } else {
        for (let tick = 0; tick < 10; tick++) await Promise.resolve();
        f.flush();
      }
      const result = await observing;
      expect(result).toMatchObject({ error: 'model_unverified', modelDiagnostic: { readContext: {
        scope: provider === 'claude' ? 'action_precheck' : 'action_final_guard', action: 'verifyModel', selectionAttemptPresent: true,
        selectionClicked: false, selectionSettled: false, selectionCompleted: false, recoveryEligible: false,
      } } });
      expect(JSON.stringify(result.modelDiagnostic)).not.toContain('PRIVATE');
      expect(picker.trigger.clicks).toBe(1);
    });

    if (provider === 'chatgpt') {
      const microtasks = async () => { for (let tick = 0; tick < 40; tick++) await Promise.resolve(); };
      const expire = async (f: any, pending: Promise<any>) => {
        await microtasks(); await new Promise(resolve => setImmediate(resolve));
        await microtasks(); f.advanceTime(1_801); f.flush(); await microtasks(); f.flush(); return pending;
      };
      const arrows = (picker: any) => picker.powerItem.events.filter((event: any) => event.type === 'keydown' && event.key.startsWith('Arrow'));
      const noSelection = (f: any, picker: any, expectedDraft = '') => {
        expect(arrows(picker)).toHaveLength(0);
        expect(picker.familyOptions.every((node: any) => node.clicks === 0)).toBe(true);
        expect(f.composer.textContent).toBe(expectedDraft); expect(f.world.__computaModelFirstSubmitted).toBeUndefined();
      };
      const closed = (picker: any, callback: () => void) => {
        const dismiss = picker.menu.onDispatch; let count = 0;
        picker.menu.onDispatch = (event: any) => { dismiss(event); if (event.key === 'Escape' && ++count === 1) callback(); };
      };
      const focusedFirstInstantInsert = async (ignoreEmptyFocusedPicker = false) => {
        const { f, picker } = setup(); picker.selected('Instant'); const expected = choice('Instant');
        // Establish the ordinary real picker proof; this scoped insert must not
        // depend on a preceding focus-only prepare or a seeded private proof.
        expect((await f.run('selectModel', { modelChoice: expected })).selected).toBe(true);
        const prompt = 'Synthetic single-operation first Instant preparation\n\n' + markerLine;
        const selection: any = { anchorNode: f.composer, focusNode: f.composer, removeAllRanges() {}, addRange() {} };
        f.window.getSelection = () => selection;
        f.document.createRange = () => ({ selectNodeContents(node: any) { selection.anchorNode = node; selection.focusNode = node; }, collapse() {} });
        const send = new Node('BUTTON', { 'aria-label': 'Send prompt' }); f.body.append(send);
        const timeline: string[] = [], queued: any[] = [];
        let insertions = 0, focuses = 0, ignoredOpenings = 0, onFocus = () => {};
        const open = picker.trigger.onClick;
        picker.trigger.onClick = () => {
          timeline.push('picker');
          if (ignoreEmptyFocusedPicker && f.document.activeElement === f.composer && !f.composer.textContent) { ignoredOpenings++; return; }
          open();
        };
        f.composer.focus = () => { focuses++; timeline.push('focus'); f.document.activeElement = f.composer; onFocus(); };
        f.composer.onDispatch = (event: any) => { if (event.type === 'input') timeline.push('input'); };
        f.document.execCommand = (command: string, _ui: boolean, text: string) => {
          expect(command).toBe('insertText'); expect(text).toBe(prompt);
          insertions++; timeline.push('literal'); f.composer.text = text;
          // Real execCommand emits its own input event. This inert fixture
          // emulates that browser behavior; an extra adapter dispatch would
          // produce a second event and fail the exact ordering assertions.
          f.composer.dispatchEvent({ type: 'input', bubbles: true, inputType: 'insertText', data: text }); return true;
        };
        // The fixture DOM is inert. Deliver exactly the records produced by a
        // simulated synchronous focus handler through the production observer's
        // takeRecords boundary, rather than calling private proof functions.
        f.world.__computaModelSignal.observer.takeRecords = () => queued.splice(0);
        const request = { prompt, expectedModelChoice: expected, submissionSequence: 1, submissionMarker: firstMarker,
          expectedSubmissionProofs: [], prepareFirstInstantInInsert: true, preparationTiming: true };
        const start = (overrides: Record<string, unknown> = {}, action = 'insert') => f.run(action, { ...request, ...overrides });
        const noInput = () => {
          expect(insertions).toBe(0); expect(f.composer.events.filter((event: any) => event.type === 'input')).toHaveLength(0);
          expect(send.clicks).toBe(0); expect(f.world.__computaModelFirstSubmitted).toBeUndefined();
        };
        return { f, picker, expected, prompt, send, timeline, queued, start, noInput,
          onFocus: (callback: () => void) => { onFocus = callback; }, counts: () => ({ insertions, focuses }), ignored: () => ignoredOpenings };
      };
      test('scoped first Instant insert proves the model before focus then performs one literal edit without separate prepare', async () => {
        const x = await focusedFirstInstantInsert(true);
        expect(x.counts()).toEqual({ insertions: 0, focuses: 0 });
        const result = await x.start();
        expect(result.error).toBeUndefined(); expect(result.inserted).toBe(true);
        expect(result.modelEvidence.selected).toEqual(x.expected);
        expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
        expect(x.timeline).toEqual(['picker', 'focus', 'literal', 'input', 'picker']);
        expect(x.counts()).toEqual({ insertions: 1, focuses: 1 }); expect(x.ignored()).toBe(0);
        expect(x.f.composer.textContent).toBe(x.prompt); expect(x.send.clicks).toBe(0);
        expect(x.f.composer.events.filter((event: any) => event.type === 'input')).toEqual([
          { type: 'input', bubbles: true, inputType: 'insertText', data: x.prompt }]);
        expect(x.f.world.__computaModelFirstSubmitted).toBeUndefined();
        expect(x.f.world.__computaChatSubmissionState.pending).toMatchObject({ sequence: 1, marker: firstMarker, phase: 'prepared' });
      });
      test('first Instant pre-input model read recovers one closed opening before any focus or text', async () => {
        for (const acknowledgement of ['ignored', 'closed']) {
          const x = await focusedFirstInstantInsert(), open = x.picker.trigger.onClick;
          let clicks = 0;
          x.picker.trigger.onClick = () => {
            if (++clicks > 1) { open(); return; }
            if (acknowledgement === 'closed') x.f.observers.forEach((o:any) => o.callback([
              { type:'attributes', target:x.picker.trigger, attributeName:'aria-expanded', oldValue:'true' }]));
          };
          const pending = x.start();
          for (let tick=0; tick<20 && clicks===0; tick++) { await microtasks(); await new Promise(resolve=>setImmediate(resolve)); }
          x.noInput(); expect(clicks).toBe(1);
          x.f.advanceTime(901); x.f.flush(); await microtasks(); x.f.flush();
          const result = await pending;
          expect({result, acknowledgement, clicks}).toMatchObject({result:{inserted:true}});
          expect(result.modelEvidence.selected).toEqual(x.expected);
          expect(x.counts()).toEqual({ insertions:1, focuses:1 }); expect(x.send.clicks).toBe(0);
          expect(x.f.world.__computaModelSelection.firstInsertPrecheckOpening.recoveryClaimed).toBe(true);
          expect(clicks).toBe(3); // Two pre-input openings and the ordinary post-insert proof.
        }
      });
      test('first Instant pre-input recovery rejects drift and remains bounded without inserting or sending', async () => {
        for (const change of ['draft', 'transient_draft', 'owner', 'route', 'work', 'model', 'header',
          'pending_replaced', 'pending_claimed', 'fingerprint', 'marker', 'expired', 'never']) {
          const x = await focusedFirstInstantInsert(), open = x.picker.trigger.onClick;
          let clicks = 0;
          x.picker.trigger.onClick = () => { if (++clicks > 1 && change !== 'never') open(); };
          const pending = x.start();
          for (let tick=0; tick<20 && clicks===0; tick++) { await microtasks(); await new Promise(resolve=>setImmediate(resolve)); }
          x.noInput(); expect(clicks).toBe(1);
          if (change === 'draft') x.f.composer.text = 'foreign draft';
          if (change === 'transient_draft') x.f.observers.forEach((o:any) => o.callback([{type:'characterData',target:x.f.composer}]));
          if (change === 'owner') x.f.world.__computaModelOwner = 'foreign';
          if (change === 'route') x.f.document.URL += '&foreign=1';
          if (change === 'work') { x.f.chatMode.values['aria-pressed']='false'; x.f.workMode.values['aria-pressed']='true'; }
          if (change === 'model') x.picker.selected('High');
          if (change === 'header') x.picker.trigger.connected = false;
          const submission = x.f.world.__computaChatSubmissionState;
          if (change === 'pending_replaced') submission.pending = { ...submission.pending };
          if (change === 'pending_claimed') submission.pending.phase = 'submitted';
          if (change === 'fingerprint') submission.pending.fingerprint = 'f'.repeat(64);
          if (change === 'marker') submission.pending.marker = 'foreign-marker';
          x.f.advanceTime(change === 'expired' ? 1801 : 901); x.f.flush(); await microtasks(); x.f.flush();
          x.f.advanceTime(901); x.f.flush(); await microtasks(); x.f.flush();
          const result = await pending; expect(result.error, change).toBeDefined(); x.noInput();
          expect(clicks, change).toBe(change === 'never' ? 2 : 1);
        }
      });
      test('scoped first Instant focus rechecks fresh ownership product model and editor before any input', async () => {
        const mutations: [string, (x: any) => void][] = [
          ['user', x => { x.f.appendUser('Foreign focus user'); }],
          ['assistant', x => { x.f.messages.append(new Node('ARTICLE', { 'data-turn': 'assistant' }, 'Foreign focus reply')); }],
          ['owner', x => { x.f.world.__computaModelOwner = 'different-owner'; }],
          ['route', x => { x.f.document.URL = 'https://chatgpt.com/c/foreign-focus'; }],
          ['temporary', x => { x.f.temporary.values['aria-label'] = 'Temporary chat'; }],
          ['work', x => { x.f.chatMode.values['aria-pressed'] = 'false'; x.f.workMode.values['aria-pressed'] = 'true'; }],
          ['power', x => { x.picker.selected('High'); }],
          ['family', x => {
            x.picker.selected('GPT-5.5');
            x.queued.push(
              { type: 'attributes', target: x.picker.familyOptions[0], attributeName: 'aria-checked', oldValue: 'true' },
              { type: 'attributes', target: x.picker.familyOptions[2], attributeName: 'aria-checked', oldValue: 'false' });
          }],
          ['pin', x => { x.f.world.__computaChatPresetPin = { ...x.f.world.__computaChatPresetPin }; }],
          ['invocation', x => { x.f.world.__computaChatActiveInvocation = {}; }],
          ['duplicate_editor', x => { x.f.body.append(new Node('DIV', { ...x.f.composer.values })); }],
          ['remounted_editor', x => {
            const old = x.f.composer, replacement = new Node('DIV', { ...old.values });
            old.parentElement.children = old.parentElement.children.filter((node: any) => node !== old);
            old.connected = false; old.parentElement = null; x.f.body.append(replacement); x.f.document.activeElement = replacement;
          }],
          ['nonempty_editor', x => { x.f.composer.text = 'Foreign focus draft'; }],
        ];
        for (const [name, mutate] of mutations) {
          const x = await focusedFirstInstantInsert(); x.onFocus(() => mutate(x));
          const result = await x.start();
          expect({ name, error: result.error }).toMatchObject({ name, error: expect.any(String) });
          expect(x.counts().focuses).toBe(1); expect(x.timeline.indexOf('picker')).toBeLessThan(x.timeline.indexOf('focus'));
          x.noInput();
        }
      });
      test('scoped first Instant focus drains Work switch-and-restore records before any input', async () => {
        const x = await focusedFirstInstantInsert();
        x.onFocus(() => {
          x.f.workMode.values['aria-pressed'] = 'true'; x.f.chatMode.values['aria-pressed'] = 'false';
          x.f.workMode.values['aria-pressed'] = 'false'; x.f.chatMode.values['aria-pressed'] = 'true';
          x.queued.push(
            { type: 'attributes', target: x.f.workMode, attributeName: 'aria-pressed', oldValue: 'false' },
            { type: 'attributes', target: x.f.chatMode, attributeName: 'aria-pressed', oldValue: 'true' },
            { type: 'attributes', target: x.f.workMode, attributeName: 'aria-pressed', oldValue: 'true' },
            { type: 'attributes', target: x.f.chatMode, attributeName: 'aria-pressed', oldValue: 'false' });
        });
        const result = await x.start();
        expect(result.error).toBe('product_mode_unverified');
        expect(x.f.world.__computaChatProductMode).toMatchObject({ invalidated: true, invalidationReason: 'work_selected' });
        expect(x.queued).toHaveLength(0); x.noInput();
      });
      test('scoped first Instant focus rejects newly associated family menus even with an unchanged closed Instant header', async () => {
        for (const removed of [false, true]) {
          const x = await focusedFirstInstantInsert();
          x.onFocus(() => {
            const menu = new Node('DIV', { id: 'focus-only-family-menu', role: 'menu', 'aria-labelledby': x.picker.trigger.values.id });
            const other = new Node('DIV', { role: 'menuitemradio', 'aria-checked': 'true' }, 'GPT-5.5'); menu.append(other);
            x.f.body.append(menu);
            x.queued.push({ type: 'childList', target: x.f.body, addedNodes: [menu], removedNodes: [] });
            if (removed) {
              x.f.body.children = x.f.body.children.filter((node: any) => node !== menu); menu.parentElement = null; menu.connected = false;
              x.queued.push({ type: 'childList', target: x.f.body, addedNodes: [], removedNodes: [menu] });
            }
          });
          const result = await x.start();
          expect(result.error).toBe('model_unverified'); expect(x.picker.primary.text).toBe('Instant');
          expect(x.picker.trigger.values['aria-expanded']).toBe('false');
          expect(x.queued).toHaveLength(0); x.noInput();
        }
      });
      test('scoped first Instant focus permits unrelated DOM rendering without another pre-input picker opening', async () => {
        const x = await focusedFirstInstantInsert();
        x.onFocus(() => {
          const status = new Node('DIV', { role: 'status' }, 'Unrelated fixture rendering'); x.f.body.append(status);
          x.queued.push({ type: 'childList', target: x.f.body, addedNodes: [status], removedNodes: [] });
        });
        const result = await x.start();
        expect(result.error).toBeUndefined(); expect(result.inserted).toBe(true);
        expect(x.queued).toHaveLength(0); expect(x.timeline).toEqual(['picker', 'focus', 'literal', 'input', 'picker']);
        expect(x.counts()).toEqual({ insertions: 1, focuses: 1 }); expect(x.send.clicks).toBe(0);
        expect(x.f.composer.events.filter((event: any) => event.type === 'input')).toEqual([
          { type: 'input', bubbles: true, inputType: 'insertText', data: x.prompt }]);
      });
      test('scoped first Instant preparation rejects invalid native request contexts before focus or input', async () => {
        const invalid: [string, Record<string, unknown>][] = [
          ['other_model', { expectedModelChoice: choice('High') }],
          ['later_sequence', { submissionSequence: 2 }],
          ['other_marker', { submissionMarker: '00000000-0000-4000-8000-000000000009' }],
          ['owned_user', { expectedUserCounts: [1] }],
          ['ambiguous_counts', { expectedUserCounts: [0, 1] }],
          ['retained_proofs', { expectedSubmissionProofs: [{ sequence: 1, fingerprint: 'a'.repeat(64) }] }],
          ['retained_conversation', { expectedConversation: 'https://chatgpt.com/' }],
          ['retained_first_fingerprint', { expectedFirstUserFingerprint: 'a'.repeat(64) }],
        ];
        for (const [name, overrides] of invalid) {
          const x = await focusedFirstInstantInsert(); const result = await x.start(overrides);
          expect({ name, error: result.error }).toMatchObject({ name, error: expect.any(String) });
          expect(x.counts().focuses).toBe(0); x.noInput();
        }
        const action = await focusedFirstInstantInsert();
        expect((await action.start({}, 'prepare')).error).toBe('not_fresh');
        expect(action.counts().focuses).toBe(0); action.noInput();
      });
      const firstInstantReadyRequest = { prepareFirstInstantInInsert: undefined, firstInstantReadinessFinalGuardOnly: true };
      test('first Instant readonly readiness uses one full final model proof and preserves exact editor checks', async () => {
        const x = await focusedFirstInstantInsert(); expect((await x.start()).inserted).toBe(true); x.timeline.length = 0;
        const ready = await x.start(firstInstantReadyRequest, 'sendReady');
        expect(ready.error).toBeUndefined(); expect(ready.sendReady).toBe(true); expect(ready.modelEvidence.selected).toEqual(x.expected);
        expect(ready.preparationTiming.modelPrecheckMs).toBeNull(); expect(ready.preparationTiming.finalGuardMs).not.toBeNull();
        expect(x.timeline).toEqual(['picker']); expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
        x.timeline.length = 0; x.f.composer.text += ' foreign draft';
        const changed = await x.start(firstInstantReadyRequest, 'sendReady');
        expect(changed.error).toBe('prompt_not_inserted'); expect(changed.sendReady).toBeUndefined();
        expect(x.timeline).toEqual([]); expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
      });
      test('first Instant readonly readiness keeps transient disabled Send observational and rechecks after enabling', async () => {
        const x = await focusedFirstInstantInsert(); expect((await x.start()).inserted).toBe(true); x.timeline.length = 0;
        x.send.disabled = true;
        const waiting = await x.start(firstInstantReadyRequest, 'sendReady');
        expect(waiting.error).toBeUndefined(); expect(waiting.sendReady).toBe(false); expect(x.timeline).toEqual(['picker']);
        x.timeline.length = 0; x.send.disabled = false;
        const ready = await x.start(firstInstantReadyRequest, 'sendReady');
        expect(ready.error).toBeUndefined(); expect(ready.sendReady).toBe(true); expect(x.timeline).toEqual(['picker']);
        expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
      });
      test('first Instant readonly readiness requires exact fresh native scope and preserves legacy prechecks', async () => {
        for (const flag of [undefined, false, 1, 'true']) {
          const x = await focusedFirstInstantInsert(); expect((await x.start()).inserted).toBe(true); x.timeline.length = 0;
          const observed = await x.start({ ...firstInstantReadyRequest, firstInstantReadinessFinalGuardOnly: flag }, 'sendReady');
          expect(observed.error).toBeUndefined(); expect(observed.sendReady).toBe(true);
          expect(observed.preparationTiming.modelPrecheckMs).not.toBeNull(); expect(x.timeline).toEqual(['picker', 'picker']);
          expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
        }
        const contexts: [string, Record<string, unknown>, string][] = [
          ['other_model', { expectedModelChoice: choice('High') }, 'sendReady'],
          ['later_sequence', { submissionSequence: 2 }, 'sendReady'],
          ['other_marker', { submissionMarker: '00000000-0000-4000-8000-000000000009' }, 'sendReady'],
          ['retained_counts', { expectedUserCounts: [0, 1] }, 'sendReady'],
          ['retained_proofs', { expectedSubmissionProofs: [{ sequence: 1, fingerprint: 'a'.repeat(64) }] }, 'sendReady'],
          ['retained_conversation', { expectedConversation: 'https://chatgpt.com/' }, 'sendReady'],
          ['retained_first_fingerprint', { expectedFirstUserFingerprint: 'a'.repeat(64) }, 'sendReady'],
          ['pending_model_defer', { deferModelVerification: true }, 'sendReady'],
          ['focus_flag_collision', { prepareFirstInstantInInsert: true }, 'sendReady'],
          ['not_readonly', {}, 'submit'],
        ];
        for (const [name, override, action] of contexts) {
          const x = await focusedFirstInstantInsert(); expect((await x.start()).inserted).toBe(true); x.timeline.length = 0;
          const observed = await x.start({ ...firstInstantReadyRequest, ...override }, action);
          expect({ name, error: observed.error }).toMatchObject({ name, error: expect.any(String) });
          expect(x.timeline).toEqual([]); expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
        }
      });
      test('first Instant readonly readiness rejects ownership product and model drift during its unchanged final proof', async () => {
        for (const drift of ['power', 'family', 'owner', 'route', 'work', 'temporary', 'user']) {
          const x = await focusedFirstInstantInsert(); expect((await x.start()).inserted).toBe(true); x.timeline.length = 0;
          const open = x.picker.trigger.onClick; let changed = false;
          x.picker.trigger.onClick = () => {
            open(); if (changed) return; changed = true;
            if (drift === 'power') x.picker.selected('High');
            if (drift === 'family') x.picker.selected('GPT-5.5');
            if (drift === 'owner') x.f.world.__computaModelOwner = 'different-owner';
            if (drift === 'route') x.f.document.URL = 'https://chatgpt.com/c/foreign-readiness';
            if (drift === 'work') { x.f.chatMode.values['aria-pressed'] = 'false'; x.f.workMode.values['aria-pressed'] = 'true'; }
            if (drift === 'temporary') x.f.temporary.values['aria-label'] = 'Temporary chat';
            if (drift === 'user') x.f.appendUser('Foreign readiness user');
          };
          const observed = await x.start(firstInstantReadyRequest, 'sendReady');
          expect(changed).toBe(true); expect(observed.error).toBeDefined(); expect(observed.sendReady).toBeUndefined();
          expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
        }
      });
      test('first Instant readonly readiness does not replace submit current-body model or enabled-Send checks', async () => {
        for (const drift of ['text', 'disabled_send', 'model']) {
          const x = await focusedFirstInstantInsert(); expect((await x.start()).inserted).toBe(true);
          expect((await x.start(firstInstantReadyRequest, 'sendReady')).sendReady).toBe(true);
          if (drift === 'text') x.f.composer.text += ' foreign body';
          if (drift === 'disabled_send') x.send.disabled = true;
          if (drift === 'model') x.picker.selected('High');
          const pending = x.f.world.__computaChatSubmissionState.pending;
          const sent = await x.start({ prepareFirstInstantInInsert: undefined,
            expectedSubmissionProofs: [{ sequence: pending.sequence, fingerprint: pending.fingerprint }] }, 'submit');
          expect(sent.error).toBe(drift === 'text' ? 'prompt_not_inserted' : drift === 'model' ? 'model_mismatch' : 'send_unavailable');
          expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
          expect(x.f.world.__computaModelFirstSubmitted).toBeUndefined();
        }
      });
      // Wait for the actual insertion/prepared-record signal, not an arbitrary
      // number of event-loop turns: real WebCrypto completion is independent.
      // This host-only bound never advances or extends the adapter's clock.
      const firstInsertHostSignal = async (signal: Promise<void>, operation: Promise<unknown>) => {
        let timeout: ReturnType<typeof setTimeout> | undefined;
        try {
          await Promise.race([signal, operation.then(() => undefined), new Promise<void>((_, reject) => {
            timeout = setTimeout(() => reject(new Error('first-insert fixture acknowledgement host deadline')), 1_000);
          })]);
        } finally { if (timeout !== undefined) clearTimeout(timeout); }
      };
      const firstInsertReadiness = async (ignoreWhenReady = false, rejectClock = false, missing = '',
        beforeDigestReturns?: () => void | Promise<void>) => {
        const { f, picker } = setup(); picker.selected('Instant'); const expected = choice('Instant');
        expect((await f.run('selectModel', { modelChoice: expected })).selected).toBe(true);
        expect((await f.run('prepare', { expectedModelChoice: expected })).prepared).toBe(true);
        const prompt = 'Synthetic editor acknowledgement request\n\n' + markerLine;
        const selection: any = { anchorNode: f.composer, focusNode: f.composer, removeAllRanges() {}, addRange() {} };
        f.window.getSelection = () => selection;
        f.document.createRange = () => ({ selectNodeContents(node: any) { selection.anchorNode = node; selection.focusNode = node; }, collapse() {} });
        let insertions = 0, openings = 0;
        let acknowledgeInsertion!: () => void;
        const insertionAcknowledged = new Promise<void>(resolve => { acknowledgeInsertion = resolve; });
        f.document.execCommand = (command: string, _ui: boolean, text: string) => {
          expect(command).toBe('insertText'); expect(text).toBe(prompt); insertions++; f.composer.text = text;
          if (insertions === 1 && f.world.__computaChatSubmissionState?.pending?.phase === 'prepared') acknowledgeInsertion();
          if (['composer', 'both'].includes(missing)) {
            f.composer.parentElement.children = f.composer.parentElement.children.filter((node: any) => node !== f.composer);
            f.composer.connected = false;
          }
          return true;
        };
        const send = new Node('BUTTON', { 'aria-label': missing === 'voice' ? 'Use voice' : 'Send prompt' });
        send.disabled = missing !== 'voice';
        if (!['send', 'both'].includes(missing)) f.body.append(send);
        const open = picker.trigger.onClick;
        picker.trigger.onClick = () => {
          if (!f.composer.textContent) { open(); return; }
          openings++;
          const currentSend = f.document.querySelectorAll('button[data-testid="send-button"], button[aria-label="Send prompt"]')[0];
          if (currentSend && !currentSend.disabled && !ignoreWhenReady) open();
        };
        const request = { prompt, expectedModelChoice: expected, submissionSequence: 1, submissionMarker: firstMarker,
          expectedSubmissionProofs: [], preparationTiming: true,
          ...(rejectClock ? { operationID: 'a909845c-2857-4b22-a66b-261b22281513' } : {}) };
        if (rejectClock) f.window.webkit.messageHandlers.computaModelClock = {
          postMessage: () => Promise.reject(new Error('PRIVATE_READINESS_CLOCK_CANARY')) };
        let settled = false;
        if (beforeDigestReturns) f.onDigest(beforeDigestReturns, prompt);
        const inserting = f.run('insert', request).then((value: any) => { settled = true; return value; });
        await firstInsertHostSignal(insertionAcknowledged, inserting);
        await microtasks();
        expect(insertions).toBe(1);
        const state = f.world.__computaChatSubmissionState, pending = state.pending;
        expect(pending.phase).toBe('prepared'); expect(state.lastVerified).toBeNull();
        const notify = (attribute?: string, target?: any) => f.observers.forEach((observer: any) => {
          if (attribute && !(observer.options?.attributes === true && observer.options.attributeFilter?.includes(attribute))) return;
          observer.callback(attribute ? [{ type: 'attributes', attributeName: attribute, target, oldValue: null }] : []);
        });
        const expire = async () => {
          if (!settled) { f.advanceTime(1_801); f.flush(); await microtasks(); f.flush(); await microtasks(); }
          return inserting;
        };
        const noReplay = () => {
          expect(insertions).toBe(1); expect(send.clicks).toBe(0);
          expect(f.world.__computaModelFirstSubmitted).toBeUndefined();
        };
        return { f, picker, expected, prompt, request, send, inserting, state, pending, notify, expire, noReplay,
          openings: () => openings, settled: () => settled };
      };
      test('first Instant readiness fixture awaits the actual prepared insertion across a delayed digest', async () => {
        let releaseDigest!: () => void, reachedDigest!: () => void;
        const digestHeld = new Promise<void>(resolve => { releaseDigest = resolve; });
        const digestEntered = new Promise<void>(resolve => { reachedDigest = resolve; });
        let entered = false, returned = false;
        const starting = firstInsertReadiness(false, false, '', async () => {
          entered = true; reachedDigest(); await digestHeld;
        }).then(value => { returned = true; return value; });
        try {
          await firstInsertHostSignal(digestEntered, starting);
          expect(entered).toBe(true);
          // Exceed the previous driver turn limit while the real digest's
          // existing hook is held. No provider/adapter clock is advanced.
          for (let tick = 0; tick < 20; tick++) { await microtasks(); await new Promise(resolve => setImmediate(resolve)); }
          expect(returned).toBe(false);
        } finally { releaseDigest(); }
        const x = await starting;
        expect(x.pending.phase).toBe('prepared'); expect(x.openings()).toBe(0); x.noReplay();
        // The ordinary unready-Send deadline remains the production refusal.
        expect((await x.expire()).error).toBe('send_unavailable'); expect(x.openings()).toBe(0); x.noReplay();
      });
      test('first Instant insert waits for editor acknowledgement before its sole final picker opening', async () => {
        const x = await firstInsertReadiness();
        // A controlled site ignores picker actions while its Send is disabled.
        // Old ordering opens immediately; no readiness proof is fabricated.
        const before = x.openings();
        x.f.advanceTime(20); x.send.disabled = false; x.notify(); await microtasks();
        if (!x.settled()) { x.f.advanceTime(901); x.f.flush(); await microtasks(); }
        const result = await x.expire();
        expect(before).toBe(0); expect(result.error).toBeUndefined(); expect(result.inserted).toBe(true);
        expect(result.modelEvidence.selected).toEqual(x.expected); expect(x.openings()).toBe(1);
        expect(result.preparationTiming).toMatchObject({ editorReadyAtEntry: false, openingRecoveryUsed: false });
        expect(typeof result.preparationTiming.editorReadinessMs).toBe('number');
        expect(x.picker.trigger.values['aria-expanded']).toBe('false'); x.noReplay();
      });
      test('first Instant readiness observes initially missing Send and editor mounts before its picker proof', async () => {
        for (const missing of ['send', 'composer', 'both']) {
          const x = await firstInsertReadiness(false, false, missing);
          expect(x.openings()).toBe(0);
          if (['composer', 'both'].includes(missing)) x.f.body.append(new Node('DIV', { ...x.f.composer.values }, x.prompt));
          if (['send', 'both'].includes(missing)) x.f.body.append(x.send);
          x.send.disabled = false; x.notify(); await microtasks();
          const result = await x.expire();
          expect(result.error).toBeUndefined(); expect(result.modelEvidence.selected).toEqual(x.expected);
          expect(result.preparationTiming.editorReadyAtEntry).toBe(false); expect(x.openings()).toBe(1); x.noReplay();
        }
      });
      test('first Instant readiness wakes for a data-testid-only Voice-to-Send transition', async () => {
        const x = await firstInsertReadiness(false, false, 'voice');
        expect(x.openings()).toBe(0); expect(x.send.disabled).toBe(false);
        // No childList, disabled, or aria-label mutation accompanies this.
        x.send.values['data-testid'] = 'send-button'; x.notify('data-testid', x.send); await microtasks();
        const result = await x.expire();
        expect(result.error).toBeUndefined(); expect(result.preparationTiming.editorReadyAtEntry).toBe(false);
        expect(result.modelEvidence.selected).toEqual(x.expected); expect(x.openings()).toBe(1); x.noReplay();
      });
      test('first Instant readiness permits exact current controls to remount without replaying editor input', async () => {
        for (const replacement of ['send', 'composer', 'both']) {
          const x = await firstInsertReadiness();
          let currentSend = x.send;
          if (replacement !== 'composer') {
            currentSend = new Node('BUTTON', { ...x.send.values });
            x.send.parentElement.children = x.send.parentElement.children.filter((node: any) => node !== x.send);
            x.send.connected = false; x.f.body.append(currentSend);
          }
          if (replacement !== 'send') {
            const editor = new Node('DIV', { ...x.f.composer.values }, x.prompt);
            x.f.composer.parentElement.children = x.f.composer.parentElement.children.filter((node: any) => node !== x.f.composer);
            x.f.composer.connected = false; x.f.body.append(editor);
          }
          currentSend.disabled = false; x.notify(); await microtasks();
          const result = await x.expire();
          expect(result.error).toBeUndefined(); expect(result.inserted).toBe(true);
          expect(result.modelEvidence.selected).toEqual(x.expected); expect(x.openings()).toBe(1);
          expect(currentSend.clicks).toBe(0); x.noReplay();
        }
      });
      test('first Instant readiness rejects ambiguous or wrong-text replacement controls', async () => {
        for (const replacement of ['duplicate_send', 'duplicate_editor', 'wrong_editor']) {
          const x = await firstInsertReadiness();
          if (replacement === 'duplicate_send') x.f.body.append(new Node('BUTTON', { ...x.send.values }));
          else {
            const editor = new Node('DIV', { ...x.f.composer.values }, replacement === 'wrong_editor' ? 'Foreign editor body' : x.prompt);
            if (replacement === 'wrong_editor') {
              x.f.composer.parentElement.children = x.f.composer.parentElement.children.filter((node: any) => node !== x.f.composer);
              x.f.composer.connected = false;
            }
            x.f.body.append(editor);
          }
          x.send.disabled = false; x.notify(); await microtasks();
          expect((await x.expire()).error).toBeDefined(); expect(x.openings()).toBe(0); x.noReplay();
        }
      });
      test('first Instant readiness rejects owner model Work and literal drift without a picker action', async () => {
        for (const mutation of ['owner', 'route', 'invocation', 'power', 'pin', 'work', 'temporary', 'body',
          'fingerprint', 'phase', 'user', 'assistant']) {
          const x = await firstInsertReadiness();
          if (mutation === 'owner') x.f.world.__computaModelOwner = 'different-owner';
          if (mutation === 'route') x.f.document.URL = 'https://chatgpt.com/c/foreign';
          if (mutation === 'invocation') x.f.world.__computaChatActiveInvocation = {};
          if (mutation === 'power') x.picker.selected('High');
          if (mutation === 'pin') x.f.world.__computaChatPresetPin = { ...x.f.world.__computaChatPresetPin };
          if (mutation === 'work') { x.f.chatMode.values['aria-pressed'] = 'false'; x.f.workMode.values['aria-pressed'] = 'true'; }
          if (mutation === 'temporary') x.f.temporary.connected = false;
          if (mutation === 'body') x.f.composer.text += 'foreign';
          if (mutation === 'fingerprint') x.pending.fingerprint = '0'.repeat(64);
          if (mutation === 'phase') x.pending.phase = 'send_claimed';
          if (mutation === 'user') x.f.body.append(new Node('ARTICLE', { 'data-turn': 'user' }));
          if (mutation === 'assistant') x.f.body.append(new Node('ARTICLE', { 'data-turn': 'assistant' }));
          x.send.disabled = false; x.notify(); await microtasks();
          const result = await x.expire();
          expect(result.error).toBeDefined(); expect(x.openings()).toBe(0); x.noReplay();
        }
      });
      test('first Instant readiness does not renew its deadline or recover an unready editor', async () => {
        for (const missing of ['', 'send', 'composer', 'both']) {
          const x = await firstInsertReadiness(false, false, missing);
          x.f.advanceTime(1_801); x.f.flush(); await microtasks();
          expect((await x.expire()).error).toBe('send_unavailable'); expect(x.openings()).toBe(0); x.noReplay();
        }
      });
      test('first Instant readiness cannot turn a rejected native clock into later positive proof', async () => {
        const x = await firstInsertReadiness(false, true);
        const result = await x.expire();
        expect(result.error).toBe('send_unavailable'); expect(x.openings()).toBe(0);
        x.send.disabled = false; x.notify(); await microtasks();
        expect((await x.inserting).error).toBe('send_unavailable'); expect(x.openings()).toBe(0);
        expect(JSON.stringify(result)).not.toContain('PRIVATE_READINESS_CLOCK_CANARY'); x.noReplay();
      });
      test('first Instant final picker inherits only the readiness budget that remains', async () => {
        const x = await firstInsertReadiness(true);
        x.f.advanceTime(1_000); x.send.disabled = false; x.notify(); await microtasks();
        expect(x.openings()).toBe(1);
        // The model proof gets the remaining ~800ms, not a new1800ms scope.
        const delay = x.f.scheduledDelays.at(-1);
        expect(delay).toBeGreaterThan(0); expect(delay).toBeLessThanOrEqual(800);
        x.f.advanceTime(801); x.f.flush(); await microtasks();
        expect((await x.expire()).error).toBeDefined(); expect(x.openings()).toBe(1); x.noReplay();
      });
      const firstVerification = async (label = 'Medium', recoveryOpens = true) => {
        const { f, picker } = setup(); picker.selected(label); const expected = choice(label);
        expect((await f.run('selectModel', { modelChoice: expected })).selected).toBe(true);
        const open = picker.trigger.onClick; let openings = 0;
        const root = {f, picker, expected, open, count: () => openings,
          request: {expectedModelChoice:expected, allowFirstChatVerificationOpening:true}};
        picker.trigger.onClick = () => { openings++; if (openings === 2 && recoveryOpens) open(); };
        return root;
      };
      const tickVerification = async (f:any, ms:number) => {
        await microtasks(); f.advanceTime(ms); f.flush(); await microtasks(); f.flush(); await microtasks();
      };
      test('first verification failures report only the original closed eligibility decision', async () => {
        const cases = [
          ['no_grant', false, 'not_claimed', 'native_grant_absent'],
          ['existing', true, 'existing', 'slot_existing'],
          ['spent', true, 'existing', 'slot_existing'],
          ['draft', true, 'ineligible', 'editor_not_empty'],
          ['counts', true, 'ineligible', 'user_context'],
          ['prepared', true, 'ineligible', 'context'],
        ] as const;
        for (const [variant, nativeGrant, slot, reason] of cases) {
          const x = await firstVerification('Medium', false);
          if (variant === 'no_grant') x.request.allowFirstChatVerificationOpening = false;
          if (variant === 'existing' || variant === 'spent')
            x.f.world.__computaModelSelection.firstVerificationOpening = { recoveryClaimed: variant === 'spent' };
          if (variant === 'draft') x.f.composer.text = 'PRIVATE_ELIGIBILITY_DRAFT';
          if (variant === 'counts') (x.request as any).expectedUserCounts = [0, 1];
          if (variant === 'prepared') x.f.world.__computaChatSubmissionState = { pending: { phase: 'prepared' } };
          const checking = x.f.run('verifyModel', x.request);
          await tickVerification(x.f, 901); await tickVerification(x.f, 901);
          const result = await checking;
          expect(result.error, variant).toBe('model_unverified'); expect(result.modelEvidence, variant).toBeUndefined();
          expect(result.modelDiagnostic.readContext.firstVerificationOpening, variant).toEqual({ nativeGrant, slot, reason });
          expect(x.count(), variant).toBe(1);
          const diagnostic = JSON.stringify(result.modelDiagnostic);
          expect(diagnostic, variant).not.toContain('PRIVATE_ELIGIBILITY_DRAFT');
          expect(diagnostic.length, variant).toBeLessThanOrEqual(8_192);
          noSelection(x.f, x.picker, variant === 'draft' ? 'PRIVATE_ELIGIBILITY_DRAFT' : '');
        }
      });
      test('first verification diagnostics do not inspect an existing slot or grant proof to changed guards', async () => {
        const x = await firstVerification('Medium', false); let slotReads = 0, privateReads = 0;
        const existing: any = {};
        Object.defineProperty(existing, 'PRIVATE_ELIGIBILITY_SLOT', { enumerable: true, get() { privateReads++; throw new Error('private slot read'); } });
        Object.defineProperty(x.f.world.__computaModelSelection, 'firstVerificationOpening', {
          configurable: true, get() { slotReads++; return existing; },
        });
        const checking = x.f.run('verifyModel', x.request);
        await tickVerification(x.f, 901); await tickVerification(x.f, 901);
        const result = await checking;
        expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
        expect(result.modelDiagnostic.readContext.firstVerificationOpening).toEqual({ nativeGrant: true, slot: 'existing', reason: 'slot_existing' });
        expect(slotReads).toBe(1); expect(privateReads).toBe(0); expect(x.count()).toBe(1);
        expect(JSON.stringify(result.modelDiagnostic)).not.toContain('PRIVATE_ELIGIBILITY_SLOT');
        expect(JSON.stringify(result.modelDiagnostic).length).toBeLessThanOrEqual(8_192); noSelection(x.f, x.picker);
        // These original guards may reject before the first-slot decision. No
        // missing decision is converted into an eligibility or recovery grant.
        for (const variant of ['mode', 'pin', 'invocation']) {
          const y = await firstVerification('Medium', false);
          if (variant === 'mode') { y.f.chatMode.values['aria-pressed'] = 'false'; y.f.workMode.values['aria-pressed'] = 'true'; }
          if (variant === 'pin') y.f.world.__computaChatPresetPin.invalidated = true;
          const rejected = y.f.run('verifyModel', y.request); await microtasks();
          if (variant === 'invocation') y.f.world.__computaChatActiveInvocation = {};
          await tickVerification(y.f, 901); await tickVerification(y.f, 901);
          const failed = await rejected;
          expect(failed.error, variant).toBeDefined(); expect(failed.modelEvidence, variant).toBeUndefined();
          expect(y.count(), variant).toBeLessThanOrEqual(1); noSelection(y.f, y.picker);
        }
        const valid = await firstVerification(), verified = valid.f.run('verifyModel', valid.request);
        await tickVerification(valid.f, 901); await tickVerification(valid.f, 901);
        expect((await verified).modelEvidence.selected).toEqual(valid.expected);
        expect(valid.count()).toBe(2); noSelection(valid.f, valid.picker);
      });
      test('fresh post-selection verification recovers one lost opening and proves the complete selected family and power', async () => {
        const x=await firstVerification(), checking=x.f.run('verifyModel',x.request);
        await tickVerification(x.f,901); await tickVerification(x.f,901);
        const result=await checking;
        expect(result.error).toBeUndefined(); expect(result.modelEvidence.selected).toEqual(x.expected);
        expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
        expect(result.modelEvidence.chatSelection.power.key).toBe('medium');
        expect(x.count()).toBe(2); noSelection(x.f,x.picker);
        const again=x.f.run('verifyModel',x.request); expect((await expire(x.f,again)).error).toBe('model_unverified');
        expect(x.count()).toBe(3); noSelection(x.f,x.picker);
      });
      test('fresh Pro verification shares one recovery for an ignored or acknowledged closed opener', async () => {
        for (const transient of [false, true]) {
          const x = await firstVerification('Pro'), checking = x.f.run('verifyModel', x.request);
          await microtasks(); expect(x.count()).toBe(1);
          if (transient) x.f.observers.forEach((observer:any) => observer.callback([
            {type:'attributes',target:x.picker.trigger,attributeName:'aria-expanded',oldValue:'true'}
          ]));
          await tickVerification(x.f,901); await tickVerification(x.f,901);
          const result=await checking;
          expect(result.error).toBeUndefined(); expect(result.modelEvidence.selected).toEqual(choice('Pro'));
          expect(result.modelEvidence.chatSelection.power.key).toBe('pro'); expect(x.count()).toBe(2);
          expect(x.f.world.__computaModelSelection.firstVerificationOpening.recoveryClaimed).toBe(true);
          noSelection(x.f,x.picker);
        }
      });
      test('fresh Pro verification requires complete proof after one acknowledged closed-menu recovery', async () => {
        for (const variant of ['same_pro', 'closed', 'late', 'wrong_power', 'wrong_family', 'work', 'replaced', 'owner', 'route', 'draft', 'restored', 'busy']) {
          const x=await firstVerification('Pro', false), checking=x.f.run('verifyModel',x.request);
          await microtasks(); expect(x.count()).toBe(1);
          // The original header briefly acknowledged opening but the menu is still closed.
          x.f.observers.forEach((o:any)=>o.callback([{type:'attributes',target:x.picker.trigger,attributeName:'aria-expanded',oldValue:'true'}]));
          x.f.advanceTime(901); x.f.flush(); await microtasks(); expect(x.count()).toBe(2);
          if (variant==='late') await tickVerification(x.f,901);
          if (variant==='draft') x.f.composer.text='unrelated unsent draft';
          if (variant==='busy') x.f.body.append(new Node('BUTTON',{'data-testid':'stop-button'}));
          if (variant==='owner') x.f.world.__computaModelOwner='foreign';
          if (variant==='route') x.f.document.URL='https://chatgpt.com/c/foreign-route';
          if (variant==='wrong_power') x.picker.selected('High');
          if (variant==='wrong_family') x.picker.selected('GPT-5.6 Sol');
          if (variant==='work') { x.f.chatMode.values['aria-pressed']='false'; x.f.workMode.values['aria-pressed']='true'; }
          if (variant==='replaced') x.f.composer.connected=false;
          if (variant==='restored') x.f.observers.forEach((o:any)=>o.callback([{type:'characterData',target:x.f.composer}]));
          if (variant!=='closed') {
            // After the one fresh opening, only the website supplies the eventual associated popup.
            x.open();
            x.f.observers.forEach((o:any)=>o.callback([{type:'childList',target:x.f.body,addedNodes:[x.picker.menu],removedNodes:[]}]));
          }
          await tickVerification(x.f,variant==='same_pro'?20:901);
          const result=await checking;
          if (variant==='same_pro') {
            expect(result.error).toBeUndefined(); expect(result.modelEvidence.selected).toEqual(x.expected);
            expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
            expect(result.modelEvidence.chatSelection.power.key).toBe('pro');
          } else { expect(result.error,variant).toBeDefined(); expect(result.modelEvidence,variant).toBeUndefined(); }
          expect(x.count(),variant).toBe(2); noSelection(x.f,x.picker,variant==='draft'?'unrelated unsent draft':'');
        }
      });
      test('fresh verification remembers same-editor detach or transient draft before and after the acknowledged close', async () => {
        for (const phase of ['before', 'after']) for (const kind of ['reinsert', 'draft']) {
          const x = await firstVerification('Pro', false);
          // Dispatch only to observers registered for the actual mutation target.
          const registrations = new Map<any, any[]>();
          const prototype = Object.getPrototypeOf(x.f.observers[0]), observe = prototype.observe;
          prototype.observe = function (target:any, options:any) {
            registrations.set(this, [...(registrations.get(this) || []), {target, options}]);
            return observe.call(this, target, options);
          };
          const checking = x.f.run('verifyModel', x.request); await microtasks();
          const editor = x.f.composer, parent = editor.parentElement;
          const target = kind==='reinsert' ? parent : editor;
          const records = kind==='reinsert' ? [
            {type:'childList',target,removedNodes:[editor],addedNodes:[]},
            {type:'childList',target,removedNodes:[],addedNodes:[editor]},
          ] : [{type:'characterData',target}];
          const change = () => {
            for (const [observer, scopes] of registrations) {
              if (scopes.some(({target: root,options}) => options[records[0].type] &&
                  (root===target || options.subtree && (root===x.f.document || root.contains?.(target))))) observer.callback(records);
            }
          };
          if (phase==='before') change();
          x.f.observers.forEach((o:any)=>o.callback([{type:'attributes',target:x.picker.trigger,attributeName:'aria-expanded',oldValue:'true'}]));
          x.f.advanceTime(901); x.f.flush(); await microtasks();
          if (phase==='after') change();
          x.open();
          x.f.observers.forEach((o:any)=>o.callback([{type:'childList',target:x.f.body,addedNodes:[x.picker.menu],removedNodes:[]}]));
          await tickVerification(x.f,30); const result=await checking;
          expect(result.error,phase+' '+kind).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
          expect(x.count()).toBe(phase==='before'?1:2); noSelection(x.f,x.picker);
        }
      });
      test('acknowledged closed first verification opens once for all powers without input or selection replay', async () => {
        for (const label of ['Instant','Medium','High','Extra High','Pro']) {
          const x=await firstVerification(label), checking=x.f.run('verifyModel',x.request);
          await microtasks();
          x.f.observers.forEach((o:any)=>o.callback([{type:'attributes',target:x.picker.trigger,attributeName:'aria-expanded',oldValue:'true'}]));
          await tickVerification(x.f,901);
          const result=await checking;
          expect(result.error,label).toBeUndefined(); expect(result.modelEvidence.selected).toEqual(x.expected);
          expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6'); expect(x.count()).toBe(2);
          expect(x.f.world.__computaModelSelection.firstVerificationOpening.recoveryClaimed).toBe(true);
          noSelection(x.f,x.picker);
          const again=x.f.run('verifyModel',x.request); expect((await expire(x.f,again)).error).toBeDefined();
          expect(x.count()).toBe(3); noSelection(x.f,x.picker);
        }
      });
      test('acknowledged closed first verification refuses a second close without a third opening or renewed deadline', async () => {
        const x=await firstVerification('Medium',false), checking=x.f.run('verifyModel',x.request);
        await microtasks();
        const acknowledged=()=>x.f.observers.forEach((o:any)=>o.callback([{type:'attributes',target:x.picker.trigger,attributeName:'aria-expanded',oldValue:'true'}]));
        acknowledged(); await tickVerification(x.f,901); expect(x.count()).toBe(2);
        expect(x.f.scheduledDelays.at(-1)).toBeGreaterThan(0);
        expect(x.f.scheduledDelays.at(-1)).toBeLessThanOrEqual(899);
        acknowledged(); await tickVerification(x.f,901);
        const result=await checking;
        expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
        expect(x.count()).toBe(2); expect(x.f.world.__computaModelSelection.firstVerificationOpening.recoveryClaimed).toBe(true);
        noSelection(x.f,x.picker);
      });
      test('acknowledged closed first verification rejects pre-recovery identity draft mode and popup ambiguity', async () => {
        for (const mutation of ['owner','route','invocation','pin','power','work','temporary','draft','restored',
          'reinsert','busy','foreign_menu','user','assistant','submitted','prepared','spent','expired','disabled']) {
          const x=await firstVerification('Medium'), checking=x.f.run('verifyModel',x.request);
          await microtasks();
          x.f.observers.forEach((o:any)=>o.callback([{type:'attributes',target:x.picker.trigger,attributeName:'aria-expanded',oldValue:'true'}]));
          if (mutation==='owner') x.f.world.__computaModelOwner='foreign';
          if (mutation==='route') x.f.document.URL='https://chatgpt.com/c/foreign';
          if (mutation==='invocation') x.f.world.__computaChatActiveInvocation={};
          if (mutation==='pin') x.f.world.__computaChatPresetPin={...x.f.world.__computaChatPresetPin};
          if (mutation==='power') x.picker.selected('High');
          if (mutation==='work') { x.f.chatMode.values['aria-pressed']='false';x.f.workMode.values['aria-pressed']='true'; }
          if (mutation==='temporary') x.f.temporary.connected=false;
          if (mutation==='draft') x.f.composer.text='unrelated unsent draft';
          if (mutation==='restored') x.f.observers.forEach((o:any)=>o.callback([{type:'characterData',target:x.f.composer}]));
          if (mutation==='reinsert') x.f.observers.forEach((o:any)=>o.callback([{type:'childList',target:x.f.composer.parentElement,removedNodes:[x.f.composer],addedNodes:[x.f.composer]}]));
          if (mutation==='busy') x.f.body.append(new Node('BUTTON',{'data-testid':'stop-button'}));
          if (mutation==='foreign_menu') x.f.body.append(new Node('DIV',{role:'menu'}));
          if (mutation==='user' || mutation==='assistant') x.f.body.append(new Node('ARTICLE',{'data-turn':mutation}));
          if (mutation==='submitted') x.f.world.__computaModelFirstSubmitted=true;
          if (mutation==='prepared') x.f.world.__computaChatSubmissionState={pending:{phase:'prepared'}};
          if (mutation==='spent') x.f.world.__computaModelSelection.firstVerificationOpening.recoveryClaimed=true;
          if (mutation==='disabled') x.picker.trigger.disabled=true;
          await tickVerification(x.f,mutation==='expired'?1801:901); await tickVerification(x.f,901);
          const result=await checking;
          expect(result.error,mutation).toBeDefined(); expect(result.modelEvidence,mutation).toBeUndefined();
          expect(x.count(),mutation).toBe(1);
          if (mutation==='submitted') {
            expect(x.f.world.__computaModelFirstSubmitted).toBe(true);
            expect(arrows(x.picker)).toHaveLength(0); expect(x.picker.familyOptions.every((node:any)=>node.clicks===0)).toBe(true);
            expect(x.f.composer.textContent).toBe('');
          } else noSelection(x.f,x.picker,mutation==='draft'?'unrelated unsent draft':'');
        }
      });
      test('fresh post-selection verification recognizes only the empty WebKit ProseMirror caret sentinel', async () => {
        for (const shape of ['sentinel', 'space', 'extra_line', 'image', 'hidden_draft', 'unmarked_br']) {
          const x = await firstVerification();
          const editor = x.f.composer;
          editor.values.class = 'ProseMirror';
          const paragraph = new Node('P');
          const br = new Node('BR', shape === 'unmarked_br' ? {} : { class: 'ProseMirror-trailingBreak' });
          paragraph.append(br); editor.append(paragraph);
          if (shape === 'space') paragraph.text = ' ';
          if (shape === 'extra_line') editor.append(new Node('P'));
          if (shape === 'image') paragraph.append(new Node('IMG'));
          if (shape === 'hidden_draft') editor.append(new Node('SPAN', { hidden: '' }, 'unsent draft'));
          Object.defineProperty(editor, 'innerText', { get: () => shape === 'hidden_draft' ? '' : '\n' });
          const checking = x.f.run('verifyModel', x.request);
          await tickVerification(x.f, 901); await tickVerification(x.f, 901);
          const result = await checking;
          if (shape === 'sentinel') {
            expect(result.error).toBeUndefined(); expect(result.modelEvidence.selected).toEqual(x.expected);
            expect(x.count()).toBe(2);
          } else {
            expect(result.error, shape).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
            expect(x.count(), shape).toBe(1);
          }
        }
      });
      test('fresh post-selection verification accepts a late first open without a second click', async () => {
        const x=await firstVerification(), checking=x.f.run('verifyModel',x.request);
        await microtasks(); expect(x.count()).toBe(1); x.f.advanceTime(850); x.open();
        x.f.observers.forEach((o:any)=>o.callback([{type:'childList',target:x.f.body,addedNodes:[x.picker.menu],removedNodes:[]}]));
        await microtasks(); await tickVerification(x.f,51);
        const result=await checking; expect(result.error).toBeUndefined(); expect(result.modelEvidence.selected).toEqual(x.expected);
        expect(x.count()).toBe(1); noSelection(x.f,x.picker);
      });
      test('fresh post-selection verification rejects the wrong checked family after a valid second opening', async () => {
        const x=await firstVerification(); let openings=0;
        x.picker.trigger.onClick=()=>{ if(++openings===2) { x.picker.selected('GPT-5.6 Sol'); x.open(); } };
        const checking=x.f.run('verifyModel',x.request); await tickVerification(x.f,901); await tickVerification(x.f,901);
        const result=await checking;
        expect(result.error).toBe('model_mismatch'); expect(result.modelEvidence).toBeUndefined();
        expect(openings).toBe(2); noSelection(x.f,x.picker);
      });
      test('fresh post-selection verification stops at two unanswered openings within the original deadline', async () => {
        const x=await firstVerification(); let openings=0; x.picker.trigger.onClick=()=>{openings++};
        const checking=x.f.run('verifyModel',x.request); await tickVerification(x.f,901);
        expect(openings).toBe(2); await tickVerification(x.f,901);
        const result=await checking; expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
        expect(openings).toBe(2); noSelection(x.f,x.picker);
      });
      test('fresh post-selection verification never recovers after pin, owner, draft, or submission drift', async () => {
        for(const variant of ['owner','pin','wrong_model','draft','post_submit','no_native_grant']) {
          const x=await firstVerification();
          if(variant==='no_native_grant') x.request.allowFirstChatVerificationOpening=false;
          if(variant==='post_submit') x.f.world.__computaModelFirstSubmitted=true;
          const checking=x.f.run('verifyModel',x.request); await microtasks();
          if(variant==='owner') x.f.world.__computaModelOwner='foreign-owner-token';
          if(variant==='pin') x.picker.trigger.connected=false;
          if(variant==='wrong_model') x.picker.selected('High');
          if(variant==='draft') x.f.composer.text='different draft';
          await tickVerification(x.f,901); await tickVerification(x.f,901);
          const result=await checking; expect(result.error,variant).toBeDefined(); expect(result.modelEvidence).toBeUndefined();
          expect(x.count(),variant).toBeLessThanOrEqual(1);
          expect(arrows(x.picker)).toHaveLength(0); expect(x.picker.familyOptions.every((node:any)=>node.clicks===0)).toBe(true);
        }
      });
      const firstInsertOpening = async (behavior: 'ignore_once' | 'late' | 'never' = 'ignore_once', editorSuffix = '', label = 'Instant', nested = false) => {
        const { f, picker } = setup(); picker.selected(label);
        if (nested) {
          f.document.body = f.body;
          f.body.children = f.body.children.filter((node:any) => node !== picker.menu);
          const host = new Node('SECTION');
          f.body.append(host); host.append(picker.menu);
        }
        const expected = choice(label);
        expect((await f.run('selectModel', { modelChoice: expected })).selected).toBe(true);
        expect((await f.run('prepare', { expectedModelChoice: expected })).prepared).toBe(true);
        const prompt = 'Synthetic literal first insert opening request\n\n' + markerLine;
        const selection: any = { anchorNode: f.composer, focusNode: f.composer, removeAllRanges() {}, addRange() {} };
        f.window.getSelection = () => selection;
        f.document.createRange = () => ({ selectNodeContents(node: any) { selection.anchorNode = node; selection.focusNode = node; }, collapse() {} });
        let insertions = 0, openings = 0;
        f.document.execCommand = (command: string, _ui: boolean, text: string) => {
          expect(command).toBe('insertText'); expect(text).toBe(prompt); insertions++; f.composer.text = text + editorSuffix; return true;
        };
        const send = new Node('BUTTON', { 'aria-label': 'Send prompt' }); f.body.append(send);
        const open = picker.trigger.onClick;
        picker.trigger.onClick = () => {
          if (!f.composer.textContent) { open(); return; }
          openings++;
          if (behavior === 'ignore_once' && openings > 1) open();
        };
        const request = { prompt, expectedModelChoice: expected, submissionSequence: 1, submissionMarker: firstMarker,
          expectedSubmissionProofs: [] };
        const inserting = f.run('insert', request);
        for (let tick = 0; tick < 20 && openings === 0; tick++) {
          await microtasks(); await new Promise(resolve => setImmediate(resolve));
        }
        expect(insertions).toBe(1); expect(openings).toBe(1); expect(f.composer.textContent).toBe(prompt + editorSuffix);
        const state = f.world.__computaChatSubmissionState, pending = state.pending;
        expect(pending).toMatchObject({ sequence: 1, marker: firstMarker, canonical: prompt, phase: 'prepared', root: null, body: null });
        expect(state.revoked).toBe(false); expect(state.lastVerified).toBeNull();
        expect(f.world.__computaModelFirstSubmitted).toBeUndefined(); expect(send.clicks).toBe(0);
        return { f, picker, expected, prompt, request, inserting, state, pending, send, open,
          counts: () => ({ insertions, openings }), powerBefore: arrows(picker).length,
          familyBefore: picker.familyOptions.map((node: any) => node.clicks) };
      };
      const finishFirstInsertWait = async (x: any, milliseconds = 901) => {
        x.f.advanceTime(milliseconds); x.f.flush(); await microtasks(); x.f.flush();
      };
      const noFirstInsertReplay = (x: any) => {
        expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
        expect(arrows(x.picker)).toHaveLength(x.powerBefore);
        expect(x.picker.familyOptions.map((node: any) => node.clicks)).toEqual(x.familyBefore);
        expect(x.f.world.__computaModelFirstSubmitted).toBeUndefined();
      };
      const preparedVerification = async (nested = false) => {
        const x=await firstInsertOpening('ignore_once', '', 'Instant', nested);
        await finishFirstInsertWait(x);
        expect((await x.inserting).inserted).toBe(true);
        expect(x.pending.firstInsertOpening.proved).toBe(true);
        let calls=0;
        x.picker.trigger.onClick=()=>{calls++; if(calls===2)x.open();};
        const grant={sequence:1,marker:firstMarker,fingerprint:x.pending.fingerprint};
        const verify=(overrides={})=>x.f.run('verifyModel',{expectedModelChoice:x.expected,expectedSubmissionProofs:[],
          preparedInstantVerificationOpening:grant,...overrides});
        return {...x,grant,verify,calls:()=>calls};
      };
      const preparedSubmit = async (label = 'Medium', skipReady = false, nested = false) => {
        const x = await firstInsertOpening('ignore_once', '', label, nested);
        await finishFirstInsertWait(x);
        expect((await x.inserting).inserted).toBe(true);
        x.picker.trigger.onClick = x.open;
        if (!skipReady) expect((await x.f.run('sendReady', x.request)).sendReady).toBe(true);
        let openings = 0;
        x.picker.trigger.onClick = () => { if (++openings > 1) x.open(); };
        return { ...x, request:{...x.request,expectedSubmissionProofs:[{sequence:1,fingerprint:x.pending.fingerprint}]}, openings: () => openings };
      };
      const preparedFirstChatReadiness = async (label = 'Medium') => {
        const x = await firstInsertOpening('ignore_once', '', label);
        await finishFirstInsertWait(x); expect((await x.inserting).inserted).toBe(true);
        let openings = 0;
        x.picker.trigger.onClick = () => { openings++; x.open(); };
        return { ...x, request: { ...x.request, firstChatReadinessFinalGuardOnly: true, preparationTiming: true },
          readinessOpenings: () => openings };
      };
      test('fresh non-Instant readonly readiness replaces only the duplicate precheck and still rejects an ignored final opening', async () => {
        // Reproduce the old Medium action_precheck refusal, without treating a
        // successful first insert as proof that another popup actually opened.
        for (const finalOnly of [false, true]) {
          const x = await preparedFirstChatReadiness(); let ignored = 0;
          x.picker.trigger.onClick = () => { ignored++; };
          const reading = x.f.run('sendReady', { ...x.request, firstChatReadinessFinalGuardOnly: finalOnly });
          await microtasks(); expect(ignored).toBe(1);
          await finishFirstInsertWait(x, 901); await finishFirstInsertWait(x, 901);
          const result = await reading;
          expect(result.error).toBeDefined(); expect(result.sendReady).toBeUndefined(); expect(result.modelEvidence).toBeUndefined();
          expect(result.modelDiagnostic.readContext.scope).toBe(finalOnly ? 'action_final_guard' : 'action_precheck');
          expect(result.modelDiagnostic.readContext.action).toBe('sendReady');
          expect(ignored).toBe(1); expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
          expect(x.f.composer.textContent).toBe(x.prompt); expect(x.f.world.__computaModelFirstSubmitted).toBeUndefined();
        }
        for (const label of ['Medium', 'High', 'Extra High', 'Pro']) {
          const x = await preparedFirstChatReadiness(label), result = await x.f.run('sendReady', x.request);
          expect(result.error, label).toBeUndefined(); expect(result.sendReady, label).toBe(true);
          expect(result.modelEvidence.selected, label).toEqual(x.expected);
          expect(result.modelEvidence.chatSelection.family).toEqual({ key: 'GPT-6', label: 'GPT-6' });
          expect(result.modelEvidence.chatSelection.power.key).toBe(label.toLowerCase().replace(' ', '-'));
          expect(result.productModeEvidence).toMatchObject({ product: 'chatgpt', mode: 'chat', temporaryTransition: 'acknowledged' });
          expect(result.preparationTiming.modelPrecheckMs).toBeNull(); expect(result.preparationTiming.finalGuardMs).not.toBeNull();
          expect(x.readinessOpenings(), label).toBe(1); expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
          expect(x.f.composer.textContent).toBe(x.prompt); expect(x.f.world.__computaModelFirstSubmitted).toBeUndefined();
          expect(x.picker.familyOptions.map((node:any) => node.clicks)).toEqual(x.familyBefore);
          expect(arrows(x.picker)).toHaveLength(x.powerBefore);
        }
      });
      test('fresh non-Instant readiness requires exact native context and literal draft while legacy readiness remains unchanged', async () => {
        for (const flag of [undefined, false, 1, 'true']) {
          const x = await preparedFirstChatReadiness();
          const result = await x.f.run('sendReady', { ...x.request, firstChatReadinessFinalGuardOnly: flag });
          expect(result.error).toBeUndefined(); expect(result.sendReady).toBe(true);
          expect(result.preparationTiming.modelPrecheckMs).not.toBeNull(); expect(x.readinessOpenings()).toBe(2);
          expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
        }
        const invalid: [string, Record<string, unknown>, string][] = [
          ['instant_is_separate', { expectedModelChoice: choice('Instant') }, 'sendReady'],
          ['foreign_label', { expectedModelChoice: { key: 'chat/latest/medium', label: 'Foreign' } }, 'sendReady'],
          ['wrong_key_label', { expectedModelChoice: { key: 'chat/latest/high', label: 'Medium' } }, 'sendReady'],
          ['observed_pro_label_is_not_native_key', { expectedModelChoice: choice('GPT-6 Pro') }, 'sendReady'],
          ['later_sequence', { submissionSequence: 2 }, 'sendReady'],
          ['other_marker', { submissionMarker: '00000000-0000-4000-8000-000000000009' }, 'sendReady'],
          ['retained_counts', { expectedUserCounts: [0, 1] }, 'sendReady'],
          ['retained_proofs', { expectedSubmissionProofs: [{ sequence: 1, fingerprint: 'a'.repeat(64) }] }, 'sendReady'],
          ['retained_conversation', { expectedConversation: 'https://chatgpt.com/' }, 'sendReady'],
          ['retained_first_fingerprint', { expectedFirstUserFingerprint: 'a'.repeat(64) }, 'sendReady'],
          ['deferred_model', { deferModelVerification: true }, 'sendReady'],
          ['focus_flag_collision', { prepareFirstInstantInInsert: true }, 'sendReady'],
          ['instant_flag_collision', { firstInstantReadinessFinalGuardOnly: true }, 'sendReady'],
          ['not_readonly', {}, 'submit'],
        ];
        for (const [name, override, action] of invalid) {
          const x = await preparedFirstChatReadiness();
          const result = await x.f.run(action, { ...x.request, ...override });
          expect(result.error, name).toBeDefined(); expect(result.sendReady, name).toBeUndefined();
          expect(x.readinessOpenings(), name).toBe(0); expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
          expect(x.f.world.__computaModelFirstSubmitted).toBeUndefined();
        }
        for (const change of ['outer_space', 'extra_lf', 'crlf', 'changed_text']) {
          const x = await preparedFirstChatReadiness();
          if (change === 'outer_space') x.f.composer.text = ' ' + x.prompt;
          if (change === 'extra_lf') x.f.composer.text = x.prompt + '\n\n';
          if (change === 'crlf') x.f.composer.text = x.prompt.replace(/\n/g, '\r\n');
          if (change === 'changed_text') x.f.composer.text = x.prompt + ' foreign';
          const result = await x.f.run('sendReady', x.request);
          expect(result.error, change).toBe('prompt_not_inserted'); expect(result.sendReady, change).toBeUndefined();
          expect(x.readinessOpenings(), change).toBe(0); expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
        }
      });
      test('fresh non-Instant readiness retains current final model product ownership and enabled-Send checks', async () => {
        for (const drift of ['power', 'family', 'owner', 'route', 'work', 'temporary', 'user']) {
          const x = await preparedFirstChatReadiness(); const open = x.picker.trigger.onClick; let changed = false;
          x.picker.trigger.onClick = () => {
            open(); if (changed) return; changed = true;
            if (drift === 'power') x.picker.selected('High');
            if (drift === 'family') x.picker.selected('GPT-5.5');
            if (drift === 'owner') x.f.world.__computaModelOwner = 'different-owner';
            if (drift === 'route') x.f.document.URL = 'https://chatgpt.com/c/foreign-readiness';
            if (drift === 'work') { x.f.chatMode.values['aria-pressed'] = 'false'; x.f.workMode.values['aria-pressed'] = 'true'; }
            if (drift === 'temporary') x.f.temporary.values['aria-label'] = 'Temporary chat';
            if (drift === 'user') x.f.appendUser('Foreign readiness user');
          };
          const reading = x.f.run('sendReady', x.request); await microtasks();
          await finishFirstInsertWait(x, 901); await finishFirstInsertWait(x, 901);
          const result = await reading;
          expect(changed, drift).toBe(true); expect(result.error, drift).toBeDefined(); expect(result.sendReady, drift).toBeUndefined();
          expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0); expect(x.f.world.__computaModelFirstSubmitted).toBeUndefined();
        }
        for (const drift of ['draft', 'same_text_composer', 'duplicate_composer', 'disabled_composer', 'state_clone', 'pending_clone', 'pending_canonical', 'pending_fingerprint']) {
          const x = await preparedFirstChatReadiness(), open = x.picker.trigger.onClick; let changed = false;
          x.picker.trigger.onClick = () => {
            open(); if (changed) return; changed = true;
            if (drift === 'draft') x.f.composer.text += ' changed during final proof';
            if (drift === 'same_text_composer') {
              const old = x.f.composer, replacement = new Node(old.tagName, { ...old.values }, x.prompt), parent = old.parentElement;
              parent.children = parent.children.map((node:any) => node === old ? replacement : node);
              replacement.parentElement = parent; old.connected = false; old.parentElement = null; x.f.document.activeElement = replacement;
            }
            if (drift === 'duplicate_composer') x.f.body.append(new Node(x.f.composer.tagName, { ...x.f.composer.values }, x.prompt));
            if (drift === 'disabled_composer') x.f.composer.disabled = true;
            if (drift === 'state_clone') x.f.world.__computaChatSubmissionState = { ...x.state };
            if (drift === 'pending_clone') x.state.pending = { ...x.pending };
            if (drift === 'pending_canonical') x.pending.canonical += ' different canonical';
            if (drift === 'pending_fingerprint') x.pending.fingerprint = '0'.repeat(64);
          };
          const reading = x.f.run('sendReady', x.request); await microtasks();
          await finishFirstInsertWait(x, 901); await finishFirstInsertWait(x, 901);
          const result = await reading;
          expect(changed, drift).toBe(true); expect(result.error, drift).toBeDefined(); expect(result.sendReady, drift).toBeUndefined();
          expect(x.readinessOpenings(), drift).toBe(1); expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
          expect(x.f.world.__computaModelFirstSubmitted).toBeUndefined();
        }
        for (const drift of ['disabled', 'remounted', 'duplicate', 'missing']) {
          const x = await preparedFirstChatReadiness(), open = x.picker.trigger.onClick; let changed = false, replacement:any = null;
          x.picker.trigger.onClick = () => {
            open(); if (changed) return; changed = true;
            if (drift === 'disabled') x.send.disabled = true;
            if (drift === 'remounted' || drift === 'missing') {
              const parent = x.send.parentElement;
              parent.children = parent.children.filter((node:any) => node !== x.send);
              x.send.parentElement = null; x.send.connected = false;
            }
            if (drift === 'remounted' || drift === 'duplicate') {
              replacement = new Node('BUTTON', { 'aria-label': 'Send prompt' }); x.f.body.append(replacement);
            }
          };
          const reading = x.f.run('sendReady', x.request); await microtasks();
          await finishFirstInsertWait(x, 901); await finishFirstInsertWait(x, 901);
          const result = await reading;
          expect(changed, drift).toBe(true); expect(result.error, drift).toBeUndefined(); expect(result.sendReady, drift).toBe(false);
          expect(result.modelEvidence.selected).toEqual(x.expected); expect(x.readinessOpenings()).toBe(1);
          expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0); expect(replacement?.clicks ?? 0).toBe(0);
          expect(x.f.world.__computaModelFirstSubmitted).toBeUndefined();
        }
        const waiting = await preparedFirstChatReadiness(); waiting.send.disabled = true;
        const result = await waiting.f.run('sendReady', waiting.request);
        expect(result.error).toBeUndefined(); expect(result.sendReady).toBe(false);
        expect(result.modelEvidence.selected).toEqual(waiting.expected); expect(waiting.readinessOpenings()).toBe(1);
        expect(waiting.counts().insertions).toBe(1); expect(waiting.send.clicks).toBe(0);
      });
      const preparedReadinessRecovery = async (label = 'Medium') => {
        const x = await preparedFirstChatReadiness(label);
        const grant = { sequence: 1, marker: firstMarker, fingerprint: x.pending.fingerprint };
        let openings = 0, claimedBeforeFirst = false;
        x.picker.trigger.onClick = () => {
          openings++;
          if (openings === 1) claimedBeforeFirst = x.pending.firstReadinessOpening?.insertProof === x.pending.firstInsertOpening
            && x.pending.firstReadinessOpening?.recoveryClaimed === false;
          if (openings === 2) x.open();
        };
        return { ...x, grant, recoveryRequest: { ...x.request, preparedChatReadinessOpening: grant },
          recoveryOpenings: () => openings, claimedBeforeFirst: () => claimedBeforeFirst };
      };
      const noReadinessInputReplay = (x:any) => {
        expect(x.counts().insertions).toBe(1); expect(x.send.clicks).toBe(0);
        expect(x.f.world.__computaModelFirstSubmitted).toBeUndefined();
        expect(x.picker.familyOptions.map((node:any) => node.clicks)).toEqual(x.familyBefore);
        expect(arrows(x.picker)).toHaveLength(x.powerBefore);
      };
      test('prepared non-Instant readiness spends one native-bound recovery and requires a fresh complete final model proof', async () => {
        for (const label of ['Medium', 'High', 'Extra High', 'Pro']) {
          const x = await preparedReadinessRecovery(label), reading = x.f.run('sendReady', x.recoveryRequest);
          await microtasks(); expect(x.recoveryOpenings(), label).toBe(1); expect(x.claimedBeforeFirst()).toBe(true);
          const slot = x.pending.firstReadinessOpening;
          expect(slot.insertProof).toBe(x.pending.firstInsertOpening); expect(slot.recoveryClaimed).toBe(false);
          await finishFirstInsertWait(x, 901); await finishFirstInsertWait(x, 100);
          const result = await reading;
          expect(result.error, label).toBeUndefined(); expect(result.sendReady, label).toBe(true);
          expect(result.modelEvidence.selected, label).toEqual(x.expected);
          expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
          expect(result.modelEvidence.chatSelection.automaticFamily.policy).toBe('highest_offered_plain_gpt');
          expect(result.modelEvidence.chatSelection.power.key).toBe(label.toLowerCase().replace(' ', '-'));
          expect(x.recoveryOpenings()).toBe(2); expect(x.pending.firstReadinessOpening).toBe(slot); expect(slot.recoveryClaimed).toBe(true);
          expect(x.picker.trigger.values['aria-expanded']).toBe('false'); expect(x.f.composer.textContent).toBe(x.prompt);
          noReadinessInputReplay(x);
          // The same native grant cannot mint another recovery on a later read.
          let repeatedOpenings = 0; x.picker.trigger.onClick = () => { repeatedOpenings++; };
          const repeat = x.f.run('sendReady', x.recoveryRequest); await microtasks();
          await finishFirstInsertWait(x, 901); await finishFirstInsertWait(x, 901);
          const refused = await repeat;
          expect(refused.error).toBeDefined(); expect(refused.modelEvidence).toBeUndefined(); expect(repeatedOpenings).toBe(1);
          expect(refused.modelDiagnostic.readContext.preparedReadinessOpening.slot).toBe('existing');
          expect(x.pending.firstReadinessOpening).toBe(slot); noReadinessInputReplay(x);
        }
        for (const wrongProof of ['power', 'family']) {
          const x = await preparedReadinessRecovery(); let openings = 0;
          x.picker.trigger.onClick = () => {
            if (++openings === 2) { x.picker.selected(wrongProof === 'power' ? 'High' : 'GPT-5.5'); x.open(); }
          };
          const reading = x.f.run('sendReady', x.recoveryRequest); await microtasks();
          await finishFirstInsertWait(x, 901); await finishFirstInsertWait(x, 901);
          const result = await reading;
          expect(result.error, wrongProof).toBeDefined(); expect(result.modelEvidence, wrongProof).toBeUndefined(); expect(openings).toBe(2);
          noReadinessInputReplay(x);
        }
      });
      test('prepared readiness opening rejects missing forged stale or previously affected grants without extra input', async () => {
        for (const mode of ['missing', 'hash', 'marker', 'sequence', 'extra', 'array', 'old_grant', 'no_ready', 'unproved_insert', 'preopened']) {
          const x = await preparedReadinessRecovery(); let openings = 0, initialEscapes = 0;
          x.picker.trigger.onClick = () => { openings++; };
          const request:any = { ...x.recoveryRequest, preparedChatReadinessOpening: { ...x.grant } };
          if (mode === 'missing') delete request.preparedChatReadinessOpening;
          if (mode === 'hash') request.preparedChatReadinessOpening.fingerprint = '0'.repeat(64);
          if (mode === 'marker') request.preparedChatReadinessOpening.marker = '00000000-0000-4000-8000-000000000009';
          if (mode === 'sequence') request.preparedChatReadinessOpening.sequence = 2;
          if (mode === 'extra') request.preparedChatReadinessOpening.extra = true;
          if (mode === 'array') request.preparedChatReadinessOpening = [x.grant];
          if (mode === 'old_grant') { delete request.preparedChatReadinessOpening; request.preparedInstantVerificationOpening = x.grant; }
          if (mode === 'no_ready') x.send.disabled = true;
          if (mode === 'unproved_insert') x.pending.firstInsertOpening.proved = false;
          if (mode === 'preopened') {
            const dispatch = x.picker.menu.onDispatch;
            x.picker.menu.onDispatch = (event:any) => { if (event.type === 'keydown' && event.key === 'Escape') initialEscapes++; dispatch?.(event); };
            x.open();
          }
          const reading = x.f.run('sendReady', request); await microtasks();
          await finishFirstInsertWait(x, 901); await finishFirstInsertWait(x, 901);
          const result = await reading;
          expect(result.error, mode).toBeDefined(); expect(result.modelEvidence, mode).toBeUndefined(); expect(openings, mode).toBe(1);
          expect(x.pending.firstReadinessOpening?.recoveryClaimed ?? false).toBe(false);
          const diagnostic = result.modelDiagnostic.readContext.preparedReadinessOpening;
          expect(Object.keys(diagnostic).sort()).toEqual(['acknowledgementSources', 'clockRejected', 'clockUnconfirmed', 'nativeGrant', 'observedAcknowledgement', 'recoveryClaimed', 'slot']);
          expect(Object.keys(diagnostic.acknowledgementSources).sort()).toEqual(['menuDescendant', 'menuRoot', 'triggerAriaExpanded', 'triggerDataState']);
          for (const value of Object.values(diagnostic.acknowledgementSources)) expect(typeof value).toBe('boolean');
          for (const field of ['clockRejected', 'clockUnconfirmed', 'nativeGrant', 'observedAcknowledgement', 'recoveryClaimed']) expect(typeof diagnostic[field]).toBe('boolean');
          expect(['existing', 'not_claimed', 'grant_refused', 'ineligible', 'established', 'prior_effect']).toContain(diagnostic.slot);
          if (['missing', 'hash', 'marker', 'sequence', 'extra', 'array', 'old_grant'].includes(mode)) expect(diagnostic.nativeGrant).toBe(false);
          if (mode === 'preopened') { expect(initialEscapes).toBe(1); expect(diagnostic.slot).toBe('prior_effect'); }
          for (const secret of [x.prompt, firstMarker, x.grant.fingerprint]) expect(JSON.stringify(diagnostic)).not.toContain(secret);
          noReadinessInputReplay(x);
        }
      });
      test('prepared readiness recovery retains transient acknowledgement draft native-clock and original-deadline refusals', async () => {
        for (const mode of ['aria', 'menu', 'transient_draft', 'draft', 'owner', 'composer', 'pending', 'prior', 'ready_link', 'send_disabled', 'send_replaced', 'header', 'expired', 'clock']) {
          const x = await preparedReadinessRecovery();
          const registrations = new Map<any, any[]>(), prototype = Object.getPrototypeOf(x.f.observers[0]), observe = prototype.observe;
          prototype.observe = function(target:any, options:any) {
            registrations.set(this, [...(registrations.get(this) || []), { target, options }]); return observe.call(this, target, options);
          };
          try {
            const notify = (records:any[]) => {
              for (const [observer, scopes] of registrations) if (scopes.some(({target: root, options}) => records.some(record =>
                options[record.type] && (root === record.target || options.subtree && (root === x.f.document || root.contains?.(record.target)))
                && (record.type !== 'attributes' || !options.attributeFilter || options.attributeFilter.includes(record.attributeName))))) observer.callback(records);
            };
            const request:any = { ...x.recoveryRequest };
            if (mode === 'clock') {
              request.operationID = 'a909845c-2857-4b22-a66b-261b22281513';
              x.f.window.webkit.messageHandlers.computaModelClock = { postMessage: () => Promise.reject(new Error('PRIVATE_READINESS_CLOCK_CANARY')) };
            }
            const reading = x.f.run('sendReady', request); await microtasks(); expect(x.recoveryOpenings(), mode).toBe(1);
            if (mode === 'aria') notify([{ type: 'attributes', target: x.picker.trigger, attributeName: 'aria-expanded', oldValue: 'true' }]);
            if (mode === 'menu') {
              const menu = new Node('DIV', { role: 'menu', 'aria-labelledby': x.picker.trigger.values.id });
              x.f.body.append(menu); x.f.body.children = x.f.body.children.filter((node:any) => node !== menu); menu.parentElement = null; menu.connected = false;
              notify([{ type: 'childList', target: x.f.body, addedNodes: [menu], removedNodes: [] },
                { type: 'childList', target: x.f.body, addedNodes: [], removedNodes: [menu] }]);
            }
            if (mode === 'transient_draft') { const old = x.f.composer.text; x.f.composer.text = 'changed'; x.f.composer.text = old; notify([{ type: 'characterData', target: x.f.composer }]); }
            if (mode === 'draft') x.f.composer.text += ' foreign';
            if (mode === 'owner') x.f.world.__computaModelOwner = 'foreign';
            if (mode === 'composer') {
              const old = x.f.composer, replacement = new Node(old.tagName, { ...old.values }, x.prompt), parent = old.parentElement;
              parent.children = parent.children.map((node:any) => node === old ? replacement : node); replacement.parentElement = parent;
              old.connected = false; old.parentElement = null;
            }
            if (mode === 'pending') x.state.pending = { ...x.pending };
            if (mode === 'prior') x.pending.firstInsertOpening = { ...x.pending.firstInsertOpening };
            if (mode === 'ready_link') x.pending.readyForSubmitOpening = { ...x.pending.firstInsertOpening };
            if (mode === 'send_disabled') x.send.disabled = true;
            if (mode === 'send_replaced') {
              const parent = x.send.parentElement; parent.children = parent.children.filter((node:any) => node !== x.send);
              x.send.connected = false; x.send.parentElement = null; x.f.body.append(new Node('BUTTON', { 'aria-label': 'Send prompt' }));
            }
            if (mode === 'header') x.picker.trigger.connected = false;
            await finishFirstInsertWait(x, mode === 'expired' ? 1801 : 901); await finishFirstInsertWait(x, 901);
            const result = await reading;
            expect(result.error, mode).toBeDefined(); expect(result.modelEvidence, mode).toBeUndefined(); expect(x.recoveryOpenings(), mode).toBe(1);
            expect(x.pending.firstReadinessOpening?.recoveryClaimed ?? false).toBe(false);
            if (mode === 'clock') {
              const diagnostic = result.modelDiagnostic.readContext.preparedReadinessOpening;
              expect(diagnostic.clockRejected).toBe(true); expect(JSON.stringify(diagnostic)).not.toContain('PRIVATE_READINESS_CLOCK_CANARY');
            }
            noReadinessInputReplay(x);
          } finally { prototype.observe = observe; }
        }
        const late = await preparedReadinessRecovery(), reading = late.f.run('sendReady', late.recoveryRequest);
        await microtasks(); expect(late.recoveryOpenings()).toBe(1); late.f.advanceTime(850); late.open(); late.f.flush(); await microtasks();
        await finishFirstInsertWait(late, 51);
        const result = await reading;
        expect(result.error).toBeUndefined(); expect(result.sendReady).toBe(true); expect(result.modelEvidence.selected).toEqual(late.expected);
        expect(late.recoveryOpenings()).toBe(1); expect(late.pending.firstReadinessOpening.recoveryClaimed).toBe(false); noReadinessInputReplay(late);
      });
      test('prepared readiness acknowledgement provenance distinguishes transient original signals without granting a model proof', async () => {
        const sourceNames = ['triggerAriaExpanded', 'triggerDataState', 'menuRoot', 'menuDescendant'];
        for (const mode of [...sourceNames, 'closed_old_value', 'foreign_trigger']) {
          const x = await preparedReadinessRecovery('Extra High'); let openings = 0;
          // All physical opening attempts are ignored: only original mutation
          // acknowledgements may suppress the existing bounded second attempt.
          x.picker.trigger.onClick = () => { openings++; };
          const registrations = new Map<any, any[]>(), prototype = Object.getPrototypeOf(x.f.observers[0]), observe = prototype.observe;
          prototype.observe = function(target:any, options:any) {
            registrations.set(this, [...(registrations.get(this) || []), { target, options }]); return observe.call(this, target, options);
          };
          try {
            const notify = (records:any[]) => {
              for (const [observer, scopes] of registrations) if (scopes.some(({target: root, options}) => records.some(record =>
                options[record.type] && (root === record.target || options.subtree && (root === x.f.document || root.contains?.(record.target)))
                && (record.type !== 'attributes' || !options.attributeFilter || options.attributeFilter.includes(record.attributeName))))) observer.callback(records);
            };
            const reading = x.f.run('sendReady', x.recoveryRequest); await microtasks(); expect(openings).toBe(1);
            expect(x.pending.firstReadinessOpening.insertProof).toBe(x.pending.firstInsertOpening);
            if (mode === 'triggerAriaExpanded' || mode === 'triggerDataState' || mode === 'closed_old_value') {
              const isState = mode === 'triggerDataState';
              notify([{ type: 'attributes', target: x.picker.trigger, attributeName: isState ? 'data-state' : 'aria-expanded',
                oldValue: mode === 'closed_old_value' ? 'false' : isState ? 'open' : 'true' }]);
            } else if (mode === 'foreign_trigger') {
              const foreign = new Node('BUTTON', { 'aria-label': 'PRIVATE_ACK_CANARY' }); x.f.body.append(foreign);
              notify([{ type: 'attributes', target: foreign, attributeName: 'aria-expanded', oldValue: 'true' }]);
            } else {
              const menu = new Node('DIV', { role: 'menu', 'aria-label': 'PRIVATE_ACK_CANARY' });
              // This menu has no association with the picker. A transient root
              // or descendant remains only an ACK signal, never accepted proof.
              const removed = mode === 'menuRoot' ? menu : new Node('SECTION', { 'aria-label': 'PRIVATE_ACK_WRAPPER' });
              if (mode === 'menuDescendant') removed.append(menu);
              x.f.body.append(removed); x.f.body.children = x.f.body.children.filter((node:any) => node !== removed);
              removed.parentElement = null; removed.connected = false;
              notify([{ type: 'childList', target: x.f.body, addedNodes: [], removedNodes: [removed] }]);
            }
            await finishFirstInsertWait(x, 901); await finishFirstInsertWait(x, 901);
            const result = await reading, acknowledged = sourceNames.includes(mode);
            expect(result.error, mode).toBeDefined(); expect(result.modelEvidence, mode).toBeUndefined();
            expect(openings, mode).toBe(acknowledged ? 1 : 2);
            const diagnostic = result.modelDiagnostic.readContext.preparedReadinessOpening;
            expect(diagnostic.nativeGrant).toBe(true); expect(diagnostic.slot).toBe('established');
            expect(diagnostic.observedAcknowledgement).toBe(acknowledged);
            expect(diagnostic.recoveryClaimed).toBe(!acknowledged);
            expect(diagnostic.acknowledgementSources).toEqual(Object.fromEntries(sourceNames.map(name => [name, name === mode])));
            expect(x.picker.trigger.values['aria-expanded']).toBe('false');
            for (const secret of [x.prompt, firstMarker, x.grant.fingerprint, 'PRIVATE_ACK_CANARY', 'PRIVATE_ACK_WRAPPER'])
              expect(JSON.stringify(diagnostic)).not.toContain(secret);
            noReadinessInputReplay(x);
          } finally { prototype.observe = observe; }
        }
      });
      for (const action of ['sendReady', 'submit', 'verifyModel'] as const) test(`prepared ${action} reopens a reciprocally linked picker detached before proof`, async () => {
        const submitting = action === 'submit', verifying = action === 'verifyModel';
        const modes = ['stable_controls', 'transient_controls', 'menu_only', 'aria_only', 'wrong_id', 'wrong_label',
          'id_drift', 'disjoint_intervals', 'duplicate_menu', 'dropped_menu_role', 'message_wrapped',
          'hidden_duplicate_menu_id', 'hidden_duplicate_trigger_id',
          'detached_repaint', 'foreign_portal', 'remounted_trigger', 'still_connected', 'send_toggled',
          'split_unmount', 'split_retained_host', 'split_reparented', 'split_wrong_label', 'split_foreign_host', 'split_remounted'];
        if (submitting || verifying) modes.push('verified_portal');
        if (submitting) modes.unshift('send_replaced_after_proof', 'send_duplicated_after_proof');
        for (const mode of modes) {
          const nested = mode === 'verified_portal', split = mode.startsWith('split_');
          const x = submitting ? await preparedSubmit('Medium', false, nested) : verifying ? await preparedVerification(nested) : await preparedReadinessRecovery('Pro');
          const { trigger } = x.picker;
          const openings = submitting ? x.openings : verifying ? x.calls : x.recoveryOpenings;
          const readRequest = submitting ? x.request : verifying ? { expectedModelChoice:x.expected,
            expectedSubmissionProofs:[], preparedInstantVerificationOpening:x.grant } : x.recoveryRequest;
          const controls = trigger.getAttribute('aria-controls'), triggerID = trigger.getAttribute('id');
          const stable = mode === 'stable_controls' || mode === 'menu_only';
          const popup = new Node('DIV', { role: 'menu', id: ['wrong_id', 'detached_repaint'].includes(mode) ? 'foreign-picker' : controls,
            'aria-labelledby': ['wrong_label', 'split_wrong_label'].includes(mode) ? 'foreign-trigger' : triggerID });
          const wrapPopup = ['stable_controls', 'duplicate_menu', 'dropped_menu_role', 'message_wrapped', 'detached_repaint'].includes(mode);
          const root = wrapPopup || split ? new Node('SECTION', mode === 'message_wrapped' ? { 'data-turn': 'assistant' } : {}) : popup;
          const body = x.f.body, portal = nested ? x.picker.menu.parentElement : mode === 'foreign_portal' ? new Node('SECTION') : body;
          Object.assign(x.f.document, { body, querySelector: (selector: string) => x.f.document.querySelectorAll(selector)[0] ?? null });
          if (mode === 'foreign_portal') body.append(portal);
          const outer = new Node('DIV');
          const anchor = mode === 'split_foreign_host' ? new Node('DIV') : body;
          if (anchor !== body) body.append(anchor);
          if (root !== popup) root.append(popup);
          if (split) outer.append(root);
          const otherMenu = ['duplicate_menu', 'dropped_menu_role'].includes(mode) ? new Node('DIV', { ...popup.values }) : null;
          if (otherMenu) root.append(otherMenu);
          const replacement = x.picker.menu;
          replacement.parentElement.children = replacement.parentElement.children.filter((node:any) => node !== replacement);
          replacement.parentElement = null;
          replacement.connected = false;
          if (mode === 'hidden_duplicate_menu_id') body.append(new Node('DIV', { ...popup.values, hidden: '' }));
          if (mode === 'hidden_duplicate_trigger_id') body.append(new Node('BUTTON', { ...trigger.values, hidden: '' }));
          if (!stable) delete trigger.values['aria-controls'];
          const click = trigger.onClick, dispatch = replacement.onDispatch;
          trigger.onClick = () => {
            if (openings() >= 1) {
              trigger.values['aria-controls'] = controls;
              if (!body.children.includes(replacement)) body.append(replacement);
            }
            click();
          };
          replacement.onDispatch = (event:any) => {
            dispatch?.(event);
            if (!stable && trigger.getAttribute('aria-expanded') === 'false') delete trigger.values['aria-controls'];
          };
          const registrations = new Map<any, { target:any, options:any }[]>();
          const prototype = Object.getPrototypeOf(x.f.observers[0]), observe = prototype.observe;
          prototype.observe = function(target:any, options:any) {
            registrations.set(this, [...(registrations.get(this) || []), { target, options }]);
            return observe.call(this, target, options);
          };
          const changeAfterProof = mode === 'send_replaced_after_proof' || mode === 'send_duplicated_after_proof';
          const query = x.f.document.querySelectorAll;
          let lateSend: any = null;
          if (changeAfterProof) x.f.document.querySelectorAll = function(selector: string) {
            // This single-selector lookup belongs to providerPageAction, after
            // its awaited recovered precheck. The picker proof uses a union.
            if (!lateSend && selector === 'button[aria-label="Send prompt"]' && openings() === 2
              && x.pending.firstSubmitOpening?.recoveryClaimed === true
              && trigger.getAttribute('aria-expanded') === 'false') {
              expect(x.pending.phase, mode).toBe('prepared');
              expect(x.f.world.__computaModelFirstSubmitted, mode).toBeUndefined();
              lateSend = new Node('BUTTON', { ...x.send.values });
              if (mode === 'send_replaced_after_proof') {
                body.children = body.children.filter((node:any) => node !== x.send);
                x.send.parentElement = null; x.send.connected = false;
              }
              body.append(lateSend);
            }
            return query.call(this, selector);
          };
          try {
            const reading = x.f.run(action, readRequest);
            await microtasks(); expect(openings(), mode).toBe(1);
            const slotName = submitting ? 'firstSubmitOpening' : verifying ? 'firstPreparedVerificationOpening' : 'firstReadinessOpening';
            const slot = x.pending[slotName];
            expect(slot.insertProof).toBe(x.pending.firstInsertOpening);
            expect(slot.recoveryClaimed).toBe(false);
            const records: any[] = [];
            const attribute = (name: string, value: string | null, target = trigger) => {
              records.push({ type: 'attributes', target, attributeName: name, oldValue: target.getAttribute(name) });
              if (value === null) delete target.values[name]; else target.values[name] = value;
            };
            const childList = (addedNodes: any[], removedNodes: any[], target = portal) =>
              records.push({ type: 'childList', target, addedNodes, removedNodes });
            const mount = () => {
              if (split) {
                anchor.append(outer); childList([outer], [], anchor);
                if (mode === 'split_reparented') childList([root], [], outer);
              } else { portal.append(root); childList([root], []); }
            };
            if (mode !== 'menu_only') attribute('aria-expanded', 'true');
            if (!stable) attribute('aria-controls', controls);
            if (mode !== 'aria_only' && mode !== 'disjoint_intervals') mount();
            if (mode === 'id_drift') attribute('aria-controls', 'foreign-picker');
            if (mode === 'dropped_menu_role') attribute('role', null, otherMenu);
            if (mode === 'send_toggled') { attribute('disabled', '', x.send); attribute('disabled', null, x.send); }
            if (mode !== 'menu_only') attribute('aria-expanded', 'false');
            if (!stable) attribute('aria-controls', null);
            if (mode === 'disjoint_intervals') mount();
            if (mode !== 'aria_only') {
              const parent = split ? outer : portal;
              parent.children = parent.children.filter((node:any) => node !== root);
              root.parentElement = null; root.connected = false; childList([], [root], parent);
              if (split && mode !== 'split_retained_host') {
                anchor.children = anchor.children.filter((node:any) => node !== outer);
                outer.parentElement = null; outer.connected = false; childList([], [outer], anchor);
                if (mode === 'split_remounted') { anchor.append(outer); childList([outer], [], anchor); }
              }
            }
            if (mode === 'still_connected') {
              root.connected = true; root.values.hidden = ''; mount();
            }
            if (mode === 'remounted_trigger') {
              const original = x.picker.replaceTrigger();
              childList([x.picker.trigger], [original], body);
            }
            for (const [observer, scopes] of registrations) {
              const relevant = records.filter((record, index) => scopes.some(({ target, options }) => options[record.type]
                && (target === record.target || options.subtree && (target === x.f.document || target.contains?.(record.target)
                  // Subtree mutations from before removal remain in the delivery batch.
                  || records.slice(index + 1).some(later => later.type === 'childList' && target.contains?.(later.target)
                    && later.removedNodes.some((node:any) => node.contains?.(record.target)))))
                && (record.type !== 'attributes' || !options.attributeFilter || options.attributeFilter.includes(record.attributeName))));
              if (relevant.length) observer.callback(relevant);
            }
            if (mode === 'detached_repaint') {
              // After observer delivery the detached wrapper can change without another document record.
              popup.parentElement = null; popup.connected = false; root.children = [];
              root.append(new Node('DIV', { ...popup.values, id: controls }));
            }
            expect(x.send.clicks, mode).toBe(0);
            await finishFirstInsertWait(x, 901); await finishFirstInsertWait(x, 901);
            const result = await reading, accepted = nested || mode === 'split_unmount' || mode === 'stable_controls' || mode === 'transient_controls';
            if (changeAfterProof) {
              expect(lateSend, mode).not.toBeNull();
              expect(lateSend.clicks + x.send.clicks, mode).toBe(0);
              expect(x.pending.phase, mode).toBe('prepared');
              expect(x.f.world.__computaModelFirstSubmitted, mode).toBeUndefined();
              expect(result.error, mode).toBe('send_unavailable');
            }
            expect(openings(), mode).toBe(accepted ? (submitting ? 3 : 2) : changeAfterProof ? 2 : 1);
            expect(slot.recoveryClaimed, mode).toBe(accepted || changeAfterProof);
            expect(x.pending[slotName]).toBe(slot);
            if (accepted) {
              expect(popup.isConnected, mode).toBe(false); expect(popup.events).toHaveLength(0);
              expect(result.error, mode).toBeUndefined();
              if (submitting) expect(result.submitted, mode).toBe(true);
              else if (!verifying) expect(result.sendReady, mode).toBe(true);
              if (!submitting) {
                expect(result.modelEvidence.selected, mode).toEqual(x.expected);
                expect(result.modelEvidence.chatSelection.family).toEqual({ key: 'GPT-6', label: 'GPT-6' });
                expect(result.modelEvidence.chatSelection.automaticFamily.policy).toBe('highest_offered_plain_gpt');
                expect(result.modelEvidence.chatSelection.power.key).toBe(verifying ? 'instant' : 'pro');
                expect(result.productModeEvidence).toMatchObject({ product: 'chatgpt', mode: 'chat', temporaryTransition: 'acknowledged' });
              }
              expect(x.picker.trigger).toBe(trigger); expect(trigger.getAttribute('aria-expanded')).toBe('false');
              expect(trigger.getAttribute('aria-controls')).toBe(stable ? controls : null);
            } else {
              expect(result.error, mode).toBeDefined(); expect(result.modelEvidence, mode).toBeUndefined();
              expect(result.sendReady, mode).toBeUndefined();
            }
            if (submitting) {
              expect(x.send.clicks, mode).toBe(accepted ? 1 : 0);
              if (!accepted) expect(x.f.composer.textContent, mode).toBe(x.prompt);
              expect(x.counts().insertions, mode).toBe(1);
              expect(x.picker.familyOptions.map((node:any) => node.clicks), mode).toEqual(x.familyBefore);
              expect(arrows(x.picker), mode).toHaveLength(x.powerBefore);
            } else {
              expect(x.f.composer.textContent).toBe(x.prompt); noReadinessInputReplay(x);
            }
          } finally { prototype.observe = observe; }
        }
      });
      test('a layout LF never substitutes for the full literal submit draft', () => {
        const source = readFileSync(new URL('../Sources/Computa/Resources/BrowserModels/chatgpt.js', import.meta.url), 'utf8');
        const definition = source.slice(source.indexOf('function chatGPTExactSubmitDraft('), source.indexOf('function chatGPTSubmissionPins('));
        const compare = new Function(definition + '\nreturn chatGPTExactSubmitDraft;')();
        const text = (data: string) => ({nodeType:3, data});
        const element = (tagName: string, childNodes: any[], attributes: string[] = []) =>
          ({nodeType:1, tagName, childNodes, firstChild:childNodes[0], attributes, getAttributeNames:()=>attributes});
        const br = element('BR', []);
        const second = text('  two 🐢 ');
        const span = element('SPAN', [second], ['data-line']);
        const first = text(' one');
        const prompt = first.data + '\n' + second.data;
        const editor = (nodes: any[], cls = 'ProseMirror') => {
          const p = element('P', nodes);
          return {isConnected:true, getAttribute:()=> 'true', classList:{contains:(name:string)=>name===cls},
            childNodes:[p], firstChild:p};
        };
        expect(compare(editor([first,br,second]), prompt+'\n', prompt)).toBe(true);
        expect(compare(editor([first,br,span]), prompt+'\n', prompt)).toBe(true);
        for (const nodes of [[first,br,span,br], [first,br,span,text('\n')], [first,br,text(second.data.trim())],
          [first,br,element('BUTTON',[second])], [first,br,element('SPAN',[second],['hidden'])],
          [first,br,element('SPAN',[span])], [first,br,element('BR',[],['class']),span],
          Array(4097).fill(text(''))]) {
          expect(compare(editor(nodes), prompt+'\n', prompt)).toBe(false);
        }
        expect(compare(editor([first,br,span], 'other'), prompt+'\n', prompt)).toBe(false);
        expect(compare(editor([first,br,span]), prompt+'\n\n', prompt)).toBe(false);
      });
      test('fresh submit precheck recovers one unacknowledged opening for each exact Chat power before a single Send', async () => {
        for (const label of ['Instant','Medium','High','Extra High','Pro']) {
          const x = await preparedSubmit(label);
          const request = x.f.run('submit', x.request);
          await microtasks(); expect(x.openings(),label).toBe(1); expect(x.send.clicks).toBe(0);
          await finishFirstInsertWait(x); await finishFirstInsertWait(x,100);
          const result=await request; expect(result.submitted,label).toBe(true);
          expect(x.send.clicks).toBe(1); expect(x.counts().insertions).toBe(1);
          expect(x.picker.familyOptions.map((node:any) => node.clicks)).toEqual(x.familyBefore);
          expect(arrows(x.picker)).toHaveLength(x.powerBefore);
        }
      });
      test('fresh submit precheck cannot reopen after ambiguity, changed draft, selected power or prior dispatch', async () => {
        for (const change of ['unready','native_hash','attempted','claimed','picked','foreign_owner','replaced_header','draft','transient_menu','transient_trigger','transient_draft','marker','prior','revoked','route','deadline','wrong_fresh_choice','never_opens']) {
          const x = await preparedSubmit('Medium', change === 'unready');
          if (change==='native_hash') x.request.expectedSubmissionProofs[0].fingerprint='0'.repeat(64);
          const request = x.f.run('submit', x.request); await microtasks();
          expect(x.openings(),change).toBe(1);
          let second=0;
          if (change==='wrong_fresh_choice' || change==='never_opens') x.picker.trigger.onClick=()=>{
            second++; if (change==='wrong_fresh_choice') { x.picker.selected('High'); x.open(); }
          };
          if (change==='attempted') x.f.world.__computaModelFirstSubmitted=true;
          if (change==='claimed') x.pending.phase='sent';
          if (change==='picked') x.f.world.__computaChatPresetPin.invalidated=true;
          if (change==='marker') x.pending.marker='foreign-marker';
          if (change==='prior') x.pending.firstInsertOpening={...x.pending.firstInsertOpening};
          if (change==='revoked') x.state.revoked=true;
          if (change==='route') x.f.document.URL+='&foreign=1';
          if (change==='transient_trigger') x.f.observers.forEach((o:any)=>o.callback([{type:'attributes',target:x.picker.trigger,attributeName:'aria-expanded',oldValue:'true'}]));
          if (change==='foreign_owner') x.f.world.__computaModelOwner='not-the-owner';
          if (change==='replaced_header') x.picker.trigger.connected=false;
          if (change==='draft') x.f.composer.text+=' ';
          if (change==='transient_menu' || change==='transient_draft') {
            const records=change==='transient_menu' ? [{type:'childList',target:x.f.body,addedNodes:[],removedNodes:[new Node('DIV',{role:'menu'})]}]
              : [{type:'characterData',target:x.f.composer}];
            x.f.observers.forEach((o:any)=>o.callback(records));
          }
          await finishFirstInsertWait(x, change==='deadline' ? 1801 : 901); await finishFirstInsertWait(x,1100);
          const result=await request;expect(result.error,change).toBeDefined();expect(x.send.clicks,change).toBe(0);
          if (change === 'transient_draft') expect(result.modelDiagnostic.readContext.preparedSubmitOpening)
            .toMatchObject({ draftChanged: true, draftChangeReason: 'editor_mutation', recoveryClaimed: false });
          if (change === 'transient_trigger') expect(result.modelDiagnostic.readContext.preparedSubmitOpening)
            .toMatchObject({ draftChanged: false, observedAcknowledgement: true,
              acknowledgementSources: { triggerAriaExpanded: true }, recoveryClaimed: false });
          expect(x.openings(),change).toBe(1);expect(second,change).toBe(['wrong_fresh_choice','never_opens'].includes(change)?1:0);
          expect(x.counts().insertions).toBe(1);
        }
      });
      test('fresh submit precheck spends the only recovery and preserves a late first acknowledgement', async () => {
        const late = await preparedSubmit();
        const answer = late.f.run('submit',late.request); await microtasks();
        late.f.advanceTime(700); late.open(); late.f.flush(); await microtasks(); late.f.flush();
        expect((await answer).submitted).toBe(true); expect(late.send.clicks).toBe(1); expect(late.pending.firstSubmitOpening.recoveryClaimed).toBe(false);
        const blocked = await preparedSubmit(); let clicks=0; blocked.picker.trigger.onClick=()=>{clicks++;};
        const first=blocked.f.run('submit',blocked.request); await microtasks();
        await finishFirstInsertWait(blocked); await finishFirstInsertWait(blocked,1000);
        expect((await first).error).toBeDefined(); expect(clicks).toBe(2); expect(blocked.send.clicks).toBe(0);
        const next=blocked.f.run('submit',blocked.request); await microtasks();
        await finishFirstInsertWait(blocked); await finishFirstInsertWait(blocked,1000);
        expect((await next).error).toBeDefined(); expect(clicks).toBe(3); expect(blocked.send.clicks).toBe(0);
      });
      test('post-insert Instant verification reopens an unacknowledged header once and reads a fresh selection',async()=>{
        const x=await preparedVerification();
        const request=x.verify(); await microtasks();
        expect(x.calls()).toBe(1); await finishFirstInsertWait(x);
        const result=await request;
        expect(result.error).toBeUndefined(); expect(result.modelEvidence.selected).toEqual(x.expected);
        expect(x.calls()).toBe(2); noFirstInsertReplay(x);
        const repeat=x.verify(); await microtasks(); await finishFirstInsertWait(x,1801);
        expect((await repeat).error).toBeDefined(); expect(x.calls()).toBe(3); noFirstInsertReplay(x);
      });
      test('post-insert Instant verification refuses changed draft, missing grant, transient open-close and expired budget',async()=>{
        for(const change of ['raw_draft','pending','sent','hash','marker','no_grant','record','picker','late','transient','removed_menu','restored_text','fresh_selection','no_prior','sequence']) {
          const x=await preparedVerification();
          const grant={...x.grant}; if(change==='hash')grant.fingerprint='0'.repeat(64); if(change==='marker')grant.marker='bad'; if(change==='sequence')grant.sequence=2;
          if(change==='no_prior')x.pending.firstInsertOpening=null;
          let changedSelectionOpenings=0;
          const read=x.verify({preparedInstantVerificationOpening:change==='no_grant'?null:grant});
          await microtasks(); expect(x.calls()).toBe(1);
          if(change==='raw_draft')x.f.composer.text+='\n';
          if(change==='pending')x.state.pending={...x.pending};
          if(change==='sent')x.pending.phase='send_claimed';
          if(change==='record')x.pending.firstInsertOpening={...x.pending.firstInsertOpening};
          if(change==='picker')x.f.world.__computaChatPresetPin.invalidated=true;
          if(change==='removed_menu'||change==='restored_text'){
            const records=change==='removed_menu' ? [{type:'childList',target:x.f.body,addedNodes:[],removedNodes:[new Node('DIV',{role:'menu'})]}]
              : [{type:'characterData',target:x.f.composer}];
            x.f.observers.forEach((o:any)=>o.callback(records));
          }
          if(change==='fresh_selection') {
            x.picker.trigger.onClick=()=>{changedSelectionOpenings++; x.picker.selected('High'); x.open();};
          }
          if(change==='transient'){
            const records=[{type:'attributes',target:x.picker.trigger,attributeName:'aria-expanded',oldValue:'true'}];
            x.f.observers.forEach((o:any)=>o.callback(records));
          }
          await finishFirstInsertWait(x,change==='late'?1801:901);
          await finishFirstInsertWait(x,901);
          const result=await read; expect(result.error,change).toBeDefined(); expect(x.calls(),change).toBe(1); expect(changedSelectionOpenings).toBe(change==='fresh_selection'?1:0); noFirstInsertReplay(x);
          if (change === 'restored_text') expect(result.modelDiagnostic.readContext.preparedVerificationOpening)
            .toMatchObject({ draftChanged: true, draftChangeReason: 'editor_mutation', recoveryClaimed: false });
          if (change === 'transient') expect(result.modelDiagnostic.readContext.preparedVerificationOpening)
            .toMatchObject({ draftChanged: false, observedAcknowledgement: true,
              acknowledgementSources: { triggerAriaExpanded: true }, recoveryClaimed: false });
        }
      });
      test('first insert final guard recovers one ignored opening after exactly one literal insertion', async () => {
        const x = await firstInsertOpening();
        await finishFirstInsertWait(x);
        // Old policy spends the whole original budget on the ignored opening.
        // Advancing the remaining budget makes that old-code failure terminal.
        if (x.counts().openings === 1) await finishFirstInsertWait(x, 901);
        const result = await x.inserting;
        expect(result.error).toBeUndefined(); expect(result.inserted).toBe(true);
        expect(result.modelEvidence.selected).toEqual(x.expected);
        expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
        expect(x.counts().openings).toBe(2); expect(x.picker.trigger.values['aria-expanded']).toBe('false');
        expect(x.state.pending).toBe(x.pending); expect(x.pending.phase).toBe('prepared'); noFirstInsertReplay(x);
        const before = x.counts().openings;
        const replay = await x.f.run('insert', x.request);
        expect(replay.error).toBeDefined(); expect(x.counts().openings).toBe(before);
        expect(x.state.pending).toBe(x.pending); noFirstInsertReplay(x);
      });
      test('first insert final guard preserves a captured canonical-equal terminal editor line break', async () => {
        const x = await firstInsertOpening('ignore_once', '\n');
        await finishFirstInsertWait(x);
        if (x.counts().openings === 1) await finishFirstInsertWait(x, 901);
        const result = await x.inserting;
        expect(result.error).toBeUndefined(); expect(result.inserted).toBe(true);
        expect(result.modelEvidence.selected).toEqual(x.expected); expect(x.counts().openings).toBe(2);
        expect(x.f.composer.textContent).toBe(x.prompt + '\n'); noFirstInsertReplay(x);
      });
      test('first insert final guard accepts a late acknowledgement without toggling its opened picker', async () => {
        const x = await firstInsertOpening('late');
        x.open(); await finishFirstInsertWait(x);
        const result = await x.inserting;
        expect(result.error).toBeUndefined(); expect(result.inserted).toBe(true);
        expect(result.modelEvidence.selected).toEqual(x.expected); expect(x.counts().openings).toBe(1);
        expect(x.picker.trigger.values['aria-expanded']).toBe('false'); noFirstInsertReplay(x);
      });
      test('first insert final guard spends its recovery once and keeps the original deadline', async () => {
        const x = await firstInsertOpening('never');
        await finishFirstInsertWait(x); await finishFirstInsertWait(x, 901);
        expect((await x.inserting).error).toBe('model_unverified'); expect(x.counts().openings).toBe(2);
        const before = x.counts().openings;
        const later = x.f.run('verifyModel', { expectedModelChoice: x.expected });
        await finishFirstInsertWait(x, 1_801);
        expect((await later).error).toBe('model_unverified'); expect(x.counts().openings).toBe(before + 1);
        noFirstInsertReplay(x);
      });
      test('first insert final guard rejects context body state and model drift before an opening recovery', async () => {
        for (const mutation of ['owner', 'route', 'invocation', 'composer_body', 'canonical_equal_body', 'composer_node', 'phase', 'sequence', 'marker',
          'pending', 'revoked', 'pin', 'power', 'work', 'temporary', 'user', 'assistant']) {
          const x = await firstInsertOpening();
          if (mutation === 'owner') x.f.world.__computaModelOwner = 'different-owner';
          if (mutation === 'route') x.f.document.URL = 'https://chatgpt.com/c/foreign';
          if (mutation === 'invocation') x.f.world.__computaChatActiveInvocation = {};
          if (mutation === 'composer_body') x.f.composer.text += 'changed';
          if (mutation === 'canonical_equal_body') x.f.composer.text += '\n';
          if (mutation === 'composer_node') {
            const old = x.f.composer, replacement = new Node('DIV', { ...old.values }, x.prompt);
            old.parentElement.children = old.parentElement.children.filter((node: any) => node !== old);
            old.connected = false; x.f.body.append(replacement);
          }
          if (mutation === 'phase') x.pending.phase = 'send_claimed';
          if (mutation === 'sequence') x.pending.sequence = 2;
          if (mutation === 'marker') x.pending.marker = '00000000-0000-4000-8000-000000000009';
          if (mutation === 'pending') x.state.pending = { ...x.pending };
          if (mutation === 'revoked') x.state.revoked = true;
          if (mutation === 'pin') x.f.world.__computaChatPresetPin.invalidated = true;
          if (mutation === 'power') x.picker.selected('High');
          if (mutation === 'work') { x.f.chatMode.values['aria-pressed'] = 'false'; x.f.workMode.values['aria-pressed'] = 'true'; }
          if (mutation === 'temporary') x.f.temporary.values['aria-label'] = 'Temporary chat';
          if (mutation === 'user') x.f.appendUser(x.prompt);
          if (mutation === 'assistant') x.f.messages.append(new Node('ARTICLE', { 'data-turn': 'assistant' }, 'Unexpected answer'));
          await finishFirstInsertWait(x);
          expect((await x.inserting).error).toBeDefined(); expect(x.counts().openings).toBe(1); noFirstInsertReplay(x);
        }
      });
      test('first insert final guard never opens again after the original deadline or native clock rejection', async () => {
        const expired = await firstInsertOpening(); await finishFirstInsertWait(expired, 1_801);
        expect((await expired.inserting).error).toBe('model_unverified'); expect(expired.counts().openings).toBe(1); noFirstInsertReplay(expired);
        const { f, picker } = setup(); picker.selected('Instant'); const expected = choice('Instant');
        expect((await f.run('selectModel', { modelChoice: expected })).selected).toBe(true);
        expect((await f.run('prepare', { expectedModelChoice: expected })).prepared).toBe(true);
        const prompt = 'Synthetic clock failure insert\n\n' + markerLine;
        const selection: any = { anchorNode: f.composer, focusNode: f.composer, removeAllRanges() {}, addRange() {} };
        f.window.getSelection = () => selection;
        f.document.createRange = () => ({ selectNodeContents(node: any) { selection.anchorNode = node; selection.focusNode = node; }, collapse() {} });
        let insertions = 0, openings = 0; const open = picker.trigger.onClick;
        f.document.execCommand = (_command: string, _ui: boolean, text: string) => { insertions++; f.composer.text = text; return true; };
        picker.trigger.onClick = () => { if (f.composer.textContent) openings++; else open(); };
        // This case targets the picker's clock after editor acknowledgement.
        // Keep that intended boundary independent of readiness/mount waiting.
        f.body.append(new Node('BUTTON', { 'aria-label': 'Send prompt' }));
        f.window.webkit.messageHandlers.computaModelClock = { postMessage: () => Promise.reject(new Error('synthetic native clock rejection')) };
        const result = await f.run('insert', { prompt, expectedModelChoice: expected, submissionSequence: 1,
          submissionMarker: firstMarker, expectedSubmissionProofs: [], operationID: 'a909845c-2857-4b22-a66b-261b22281513' });
        expect(result.error).toBe('model_unverified'); expect(insertions).toBe(1); expect(openings).toBe(1);
        expect(arrows(picker)).toHaveLength(0); expect(picker.familyOptions.every((node: any) => node.clicks === 0)).toBe(true);
        expect(f.world.__computaModelFirstSubmitted).toBeUndefined();
      });
      test('all five stable intents use the enabled Power item and AX-hidden SPAN metadata with concrete family proof', async () => {
        for (const [index, label] of ['Instant', 'Medium', 'High', 'Extra High', 'Pro'].entries()) {
          const { f, picker } = setup();
          expect(picker.slider.tagName).toBe('SPAN'); expect(picker.powerItem.values['aria-label']).toBe('Power');
          expect(picker.slider.values['aria-label']).toBeUndefined();
          expect(picker.slider.values['aria-hidden']).toBe('true');
          const result = await f.run('selectModel', { modelChoice: choice(label) });
          expect(result).toMatchObject({ selected: true, modelEvidence: { selected: choice(label), source: selectionSource,
            verification: 'website_selection', chatSelection: { family: { key: 'GPT-6', label: 'GPT-6' },
              power: { key: choice(label).key.slice('chat/latest/'.length), label },
              automaticFamily: { policy: 'highest_offered_plain_gpt', offered: ['GPT-6', 'GPT-5.5'] } } } });
          expect(result.modelEvidence.response).toBeUndefined(); expect(picker.slider.values['aria-valuenow']).toBe(String(index));
          expect(arrows(picker)).toHaveLength(Math.abs(index - 1));
          expect(picker.slider.events).toHaveLength(0);
          expect(picker.familyOptions.every((node: any) => node.clicks === 0)).toBe(true);
          expect((await f.run('selectModel', { modelChoice: choice(label) })).selected).toBe(true);
          expect(arrows(picker)).toHaveLength(Math.abs(index - 1));
        }
      });
      test('self and wrapper accessibility suppression below Power preserve all five presets without input on metadata', async () => {
        for (const [attribute, wrapper] of [['inert', false], ['aria-hidden', false], ['inert', true], ['aria-hidden', true]] as const) {
          for (const [index, label] of ['Instant', 'Medium', 'High', 'Extra High', 'Pro'].entries()) {
            const { f, picker } = setup(); delete picker.slider.values['aria-hidden'];
            if (wrapper) {
              const container = new Node('DIV', { [attribute]: attribute === 'inert' ? '' : 'true' });
              picker.powerItem.children = []; container.append(picker.slider); picker.powerItem.append(container);
            } else picker.slider.values[attribute] = attribute === 'inert' ? '' : 'true';
            picker.showPower();
            const diagnostic = (await f.run('modelDiagnostic')).modelDiagnostic.chatPower;
            expect(diagnostic).toMatchObject({ itemEnabled: true, metadataWithinPower: true,
              metadataInertWithinPower: attribute === 'inert', metadataAriaHiddenWithinPower: attribute === 'aria-hidden',
              powerInertAtOrAbove: false, powerAriaHiddenAtOrAbove: false, ordinal: 1 });
            const result = await f.run('selectModel', { modelChoice: choice(label) });
            expect(result).toMatchObject({ selected: true, modelEvidence: { selected: choice(label),
              chatSelection: { family: { key: 'GPT-6', label: 'GPT-6' },
                power: { key: choice(label).key.slice('chat/latest/'.length), label } } } });
            expect(arrows(picker)).toHaveLength(Math.abs(index - 1)); expect(picker.slider.events).toHaveLength(0);
            expect(picker.familyOptions.every((node: any) => node.clicks === 0)).toBe(true);
            expect(f.composer.textContent).toBe(''); expect(f.world.__computaModelFirstSubmitted).toBeUndefined();
          }
        }
      });
      test('power diagnostics report finite physical metadata without attribute values or page content', async () => {
        const { f, picker } = setup(); picker.showPower();
        picker.slider.values.inert = 'PRIVATE_INERT_VALUE'; picker.slider.values['data-account-id'] = 'PRIVATE_ACCOUNT_VALUE';
        picker.slider.text = 'PRIVATE_METADATA_TEXT';
        const result = await f.run('modelDiagnostic');
        expect(result.modelDiagnostic.chatPower).toEqual({ physicalItemCount: 1, physicalSliderCount: 1,
          itemVisible: true, itemEnabled: true, sliderPhysical: true, sliderInertSelf: true,
          sliderInertAncestor: false, sliderAriaHidden: true, sliderDisabled: false, metadataWithinPower: true,
          metadataInertWithinPower: true, metadataAriaHiddenWithinPower: true,
          powerInertAtOrAbove: false, powerAriaHiddenAtOrAbove: false, shapeRecognized: true, ordinal: 1 });
        expect(JSON.stringify(result.modelDiagnostic)).not.toContain('PRIVATE');
        expect(JSON.stringify(result.modelDiagnostic).length).toBeLessThanOrEqual(8192); noSelection(f, picker);
        picker.slider.values['aria-valuenow'] = 'PRIVATE_ORDINAL_VALUE';
        expect((await f.run('modelDiagnostic')).modelDiagnostic.chatPower).toMatchObject({ shapeRecognized: false, ordinal: null });
        expect(JSON.stringify((await f.run('modelDiagnostic')).modelDiagnostic)).not.toContain('PRIVATE');
      });
      test('metadata suppression never excuses inert or aria-hidden Power authority at or above the item', async () => {
        for (const [flag, change] of [
          ['powerInertAtOrAbove', (p: any) => { p.powerItem.values.inert = ''; }],
          ['powerAriaHiddenAtOrAbove', (p: any) => { p.powerItem.values['aria-hidden'] = 'true'; }],
          ['powerInertAtOrAbove', (p: any) => {
            const wrapper = new Node('DIV', { inert: '' }); p.menu.children = []; wrapper.append(p.powerItem); p.menu.append(wrapper, p.secondary);
          }],
          ['powerAriaHiddenAtOrAbove', (p: any) => {
            const wrapper = new Node('DIV', { 'aria-hidden': 'true' }); p.menu.children = []; wrapper.append(p.powerItem); p.menu.append(wrapper, p.secondary);
          }],
        ] as const) {
          const { f, picker } = setup(); picker.showPower(); change(picker);
          const open = picker.trigger.onClick;
          picker.trigger.onClick = () => {
            open();
            // React-style popup remounts must retain this negative fixture's
            // blocked authority instead of removing its ancestor wrapper.
            if (picker.menu.contains(picker.powerItem)) change(picker);
          };
          const diagnostic = (await f.run('modelDiagnostic')).modelDiagnostic.chatPower;
          expect(diagnostic.metadataAriaHiddenWithinPower).toBe(true); expect(diagnostic[flag]).toBe(true);
          expect(diagnostic.sliderPhysical).toBe(true); expect(diagnostic.ordinal).toBeNull();
          const result = await expire(f, f.run('selectModel', { modelChoice: choice(target) }));
          expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
          expect(result.modelChoices).toBeUndefined(); noSelection(f, picker); expect(picker.slider.events).toHaveLength(0);
        }
      });
      test('foreign-scope or CSS-hidden metadata cannot supply power proof or input authority', async () => {
        for (const change of [
          (p: any) => { p.powerItem.children = []; p.secondary.append(p.slider); },
          (p: any) => { p.slider.values.hidden = ''; },
          (p: any) => {
            const wrapper = new Node('DIV', { hidden: '' }); p.powerItem.children = []; wrapper.append(p.slider); p.powerItem.append(wrapper);
          },
        ]) {
          const { f, picker } = setup(); picker.showPower(); change(picker);
          expect((await f.run('modelDiagnostic')).modelDiagnostic.chatPower).toMatchObject({ metadataWithinPower: false, ordinal: null });
          const result = await expire(f, f.run('selectModel', { modelChoice: choice(target) }));
          expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined(); noSelection(f, picker);
          expect(picker.slider.events).toHaveLength(0);
        }
      });
      test('Power focus cannot grant input after metadata replacement or power drift', async () => {
        for (const change of [
          (p: any) => { p.selected('Pro'); },
          (p: any) => { p.powerItem.children = []; p.powerItem.append(new Node('SPAN', { ...p.slider.values })); },
        ]) {
          const { f, picker } = setup(); const focus = picker.powerItem.focus;
          picker.powerItem.focus = () => { focus(); change(picker); };
          const result = await f.run('selectModel', { modelChoice: choice(target) });
          expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
          noSelection(f, picker); expect(picker.slider.events).toHaveLength(0);
        }
      });
      test('unknown closed headers cannot bootstrap input or model selection', async () => {
        for (const label of ['Thinking harder', 'GPT-6', 'GPT-6 Pro', 'High Work', 'PRIVATE_HEADER']) {
          const { f, picker } = setup(); picker.primary.text = label;
          const result = await f.run('selectModel', { modelChoice: choice(target) });
          expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
          expect(picker.trigger.clicks).toBe(0); noSelection(f, picker);
          expect(JSON.stringify(result.modelDiagnostic)).not.toContain('PRIVATE');
        }
      });
      test('exact rendered composite headers preserve all five Power and checked family proofs', async () => {
        for (const [index, label] of ['Instant', 'Medium', 'High', 'Extra High', 'Pro'].entries()) {
          const { f, picker } = setup(false, { closedCompositeHeader: true });
          picker.primary.values['aria-hidden'] = 'true';
          const diagnostic = (await f.run('modelDiagnostic')).modelDiagnostic.chatHeader;
          expect(diagnostic.presentation).toBe('generic_power');
          expect(diagnostic.textShape.innerText).toMatchObject({ presentation: 'generic_power', powerOrdinal: 1 });
          const result = await f.run('selectModel', { modelChoice: choice(label) });
          expect(result.selected).toBe(true); expect(result.modelEvidence.selected).toEqual(choice(label));
          expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
          expect(arrows(picker)).toHaveLength(Math.abs(index - 1));
          expect((await f.run('verifyModel', { expectedModelChoice: choice(label) })).modelEvidence.selected).toEqual(choice(label));
          expect(arrows(picker)).toHaveLength(Math.abs(index - 1));
        }
      });
      const preserveOpenPowerHeader = (picker: any) => {
        for (const node of [picker.trigger, picker.secondary]) {
          const click = node.onClick;
          node.onClick = () => {
            const before = picker.primary.text; click();
            if (picker.menu.values.hidden === undefined) picker.primary.text = before;
          };
        }
      };
      test('fresh power steps await the delayed header before proving all five presets without replay', async () => {
        for (const start of ['Instant', 'Pro']) for (const [index, label] of ['Instant', 'Medium', 'High', 'Extra High', 'Pro'].entries()) {
          const { f, picker } = setup(false, { closedCompositeHeader: true });
          const steps = Math.abs(index - (start === 'Instant' ? 0 : 4));
          picker.selected(start); preserveOpenPowerHeader(picker);
          const dispatch = picker.powerItem.onDispatch; let settlements = 0;
          picker.powerItem.onDispatch = (event: any) => {
            const previous = picker.primary.text; dispatch(event);
            if (!event.key?.startsWith('Arrow')) return;
            const next = ['Instant', 'Medium', 'High', 'Extra High', 'Pro'][Number(picker.slider.values['aria-valuenow'])];
            setImmediate(() => {
              settlements++; picker.primary.text = 'Thinking effort\n\n' + next;
              const record = { type: 'characterData', target: { nodeType: 3, parentElement: picker.primary,
                textContent: picker.primary.text }, oldValue: previous };
              for (const observer of [...f.observers]) observer.callback([record]);
            });
          };
          const result = await f.run('selectModel', { modelChoice: choice(label) });
          expect(result.selected).toBe(true); expect(result.modelEvidence.selected).toEqual(choice(label));
          expect(result.modelEvidence.chatSelection.power.label).toBe(label);
          expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
          expect(arrows(picker)).toHaveLength(steps); expect(settlements).toBe(steps);
          expect(picker.trigger.clicks).toBe(1);
          expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
          expect(picker.familyOptions.every((node: any) => node.clicks === 0)).toBe(true);
          expect(f.composer.textContent).toBe(''); expect(f.world.__computaModelFirstSubmitted).toBeUndefined();
          expect((await f.run('verifyModel', { expectedModelChoice: choice(label) })).modelEvidence.selected).toEqual(choice(label));
          expect(arrows(picker)).toHaveLength(steps);
        }
      });
      test('Medium to Instant confirms the slider, checked family and closed header after generic open chrome', async () => {
        for (const reset of [false, true]) {
          const { f, picker } = setup(false, { closedCompositeHeader: true, resetToPowerOnClose: true });
          preserveOpenPowerHeader(picker);
          const dispatch = picker.powerItem.onDispatch;
          picker.powerItem.onDispatch = (event: any) => {
            dispatch(event);
            setImmediate(() => {
              picker.primary.text = 'Thinking effort';
              for (const observer of [...f.observers]) observer.callback([]);
            });
          };
          const openFamily = picker.secondary.onClick;
          picker.secondary.onClick = () => { openFamily(); if (reset) picker.selected('Medium'); };
          const result = await f.run('selectModel', { modelChoice: choice('Instant') });
          expect(arrows(picker)).toHaveLength(1);
          if (reset) {
            expect(result.error).toBe('model_mismatch'); expect(result.modelEvidence).toBeUndefined();
            expect(f.world.__computaChatPresetPin).toBeUndefined();
          } else {
            expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
            expect(result.modelEvidence.chatSelection.power.key).toBe('instant');
            expect(picker.trigger.clicks).toBe(1);
            expect(result.modelDiagnostic.powerTransition).toMatchObject({ from: 1, observed: 0, header: 'generic' });
            expect((await f.run('verifyModel', { expectedModelChoice: choice('Instant') })).modelEvidence.selected).toEqual(choice('Instant'));
          }
        }
      });
      const pendingPowerHeader = async () => {
        const { f, picker } = setup(false, { closedCompositeHeader: true });
        picker.selected('Instant'); preserveOpenPowerHeader(picker);
        const clocks: { milliseconds: number; expire: () => void }[] = [];
        let registered!: () => void;
        const registration = new Promise<void>(resolve => { registered = resolve; });
        f.window.webkit.messageHandlers.computaModelClock = { postMessage: (body: any) => new Promise(resolve => {
          clocks.push({ milliseconds: body.milliseconds, expire: () => resolve(true) }); registered();
        }) };
        const pending = f.run('selectModel', { modelChoice: choice('Medium'),
          operationID: '6c78ca4d-4c47-46f5-b3c8-8175d4eb1549' });
        await Promise.race([registration, pending.then((result: any) => {
          throw new Error('Retained header returned before settlement: ' + result.error);
        })]);
        expect(arrows(picker)).toHaveLength(1); expect(picker.secondary.clicks).toBe(0);
        expect(picker.primary.text).toBe('Thinking effort\n\nInstant');
        expect(picker.slider.values['aria-valuenow']).toBe('1');
        expect(clocks).toHaveLength(1); expect(clocks[0].milliseconds).toBeLessThanOrEqual(1_800);
        const wake = (label = 'Medium', oldValue = 'Thinking effort\n\nInstant') => {
          picker.primary.text = 'Thinking effort\n\n' + label;
          const record = { type: 'characterData', target: { nodeType: 3, parentElement: picker.primary,
            textContent: picker.primary.text }, oldValue };
          for (const observer of [...f.observers]) observer.callback([record]);
        };
        return { f, picker, pending, clocks, wake };
      };
      test('power header settlement preserves timeout, structure, product and transient mismatch failures', async () => {
        for (const drift of ['timeout', 'late_positive', 'third_header', 'unknown_header', 'slider_only', 'owner', 'work', 'replaced_slider', 'transient_third', 'transient_slider']) {
          const { f, picker, pending, clocks, wake } = await pendingPowerHeader();
          if (drift === 'timeout') { f.advanceTime(1_801); clocks[0].expire(); }
          else {
            if (drift === 'late_positive') f.advanceTime(1_801);
            if (drift === 'transient_slider') for (const observer of [...f.observers]) observer.callback([
              { type: 'attributes', target: picker.slider, attributeName: 'aria-valuenow', oldValue: '1' },
              { type: 'attributes', target: picker.slider, attributeName: 'aria-valuenow', oldValue: '2' },
            ]);
            if (drift === 'slider_only') picker.slider.values['aria-valuenow'] = '2';
            if (drift === 'owner') f.world.__computaModelOwner = 'changed-owner';
            if (drift === 'work') { f.chatMode.values['aria-pressed'] = 'false'; f.workMode.values['aria-pressed'] = 'true'; }
            if (drift === 'replaced_slider') { picker.powerItem.children = []; picker.powerItem.append(new Node('SPAN', { ...picker.slider.values })); }
            wake(drift === 'third_header' ? 'High' : drift === 'unknown_header' ? 'Unknown' : 'Medium',
              drift === 'transient_third' ? 'Thinking effort\n\nPro' : 'Thinking effort\n\nInstant');
          }
          const result = await pending;
          expect(result.error).toBeDefined(); expect(result.modelEvidence).toBeUndefined();
          expect(f.world.__computaChatPresetPin).toBeUndefined();
          expect(f.world.__computaModelSelection.completed).toBe(false);
          expect(arrows(picker)).toHaveLength(1); expect(picker.secondary.clicks, drift).toBe(0);
          expect(picker.familyOptions.every((node: any) => node.clicks === 0)).toBe(true);
          expect(f.composer.textContent).toBe(''); expect(f.world.__computaModelFirstSubmitted).toBeUndefined();
          expect((await f.run('selectModel', { modelChoice: choice('Medium') })).selected).toBeUndefined();
          expect(arrows(picker)).toHaveLength(1);
        }
      });
      test('composite positive grammar rejects compact duplicate unknown and family text without textContent authority', async () => {
        for (const label of ['Thinking effortInstant', 'Thinking effort Instant Pro', 'Thinking effort Thinking effort Instant',
          'Thinking effort GPT-6', 'Thinking effort GPT-6 Pro', 'Prefix Thinking effort Instant', 'Thinking effort Instant suffix',
          'thinking effort Instant', 'Thinking effort PRIVATE_POWER']) {
          const { f, picker } = setup(); picker.primary.text = label;
          const result = await f.run('selectModel', { modelChoice: choice(initial) });
          expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
          expect(result.modelDiagnostic.chatHeader.presentation).toBe('unknown');
          expect(picker.trigger.clicks).toBe(0); noSelection(f, picker);
          expect(JSON.stringify(result)).not.toContain('PRIVATE');
        }
        const { f, picker } = setup(); picker.primary.text = 'Thinking effort Instant';
        Object.defineProperty(picker.trigger, 'innerText', { get: () => 'PRIVATE_RENDERED_UNKNOWN' });
        const result = await f.run('selectModel', { modelChoice: choice('Instant') });
        expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
        expect(result.modelDiagnostic.chatHeader.textShape.textContent.presentation).toBe('generic_power');
        expect(picker.trigger.clicks).toBe(0); noSelection(f, picker);
        expect(JSON.stringify(result)).not.toContain('PRIVATE');
      });
      test('composite current power contradicting the actual menu or pinned power is never repaired', async () => {
        const first = setup(false, { closedCompositeHeader: true });
        first.picker.primary.text = 'Thinking effort\n\nInstant'; // Actual slider remains Medium.
        const rejected = await first.f.run('selectModel', { modelChoice: choice('Instant') });
        expect(rejected.error).toBe('model_unverified'); noSelection(first.f, first.picker);
        const later = setup(false, { closedCompositeHeader: true }); later.picker.selected('Instant');
        expect((await later.f.run('selectModel', { modelChoice: choice('Instant') })).selected).toBe(true);
        const opens = later.picker.trigger.clicks; later.picker.primary.text = 'Thinking effort\n\nPro';
        expect((await later.f.run('verifyModel', { expectedModelChoice: choice('Instant') })).error).toBe('model_mismatch');
        expect(later.picker.trigger.clicks).toBe(opens); noSelection(later.f, later.picker);
      });
      test('composite suppressed header text drift restored in one batch invalidates its pin', async () => {
        for (const attribute of ['aria-hidden', 'inert']) {
          const { f, picker } = setup(false, { closedCompositeHeader: true }); picker.selected('Instant');
          picker.primary.values[attribute] = attribute === 'inert' ? '' : 'true';
          expect((await f.run('selectModel', { modelChoice: choice('Instant') })).selected).toBe(true);
          const pin = f.world.__computaChatPresetPin, opens = picker.trigger.clicks;
          pin.headerObserver.callback([{ type: 'characterData', target: { nodeType: 3,
            parentElement: picker.primary, textContent: 'Thinking effort\n\nInstant' }, oldValue: 'Thinking effort\n\nPro' }]);
          expect(pin.invalidationReason).toBe('header_mutation');
          expect((await f.run('verifyModel', { expectedModelChoice: choice('Instant') })).error).toBe('model_mismatch');
          expect(picker.trigger.clicks).toBe(opens); noSelection(f, picker);
        }
      });
      test('split composite subtree drift retains detached header lineage but ignores a foreign subtree', async () => {
        for (const attribute of ['aria-hidden', 'inert']) for (const foreign of [false, true]) {
          const { f, picker } = setup(false, { closedCompositeHeader: true }); picker.selected('Instant');
          expect((await f.run('selectModel', { modelChoice: choice('Instant') })).selected).toBe(true);
          const pin = f.world.__computaChatPresetPin, original = picker.primary;
          const parent = foreign ? f.body : picker.trigger;
          const wrong = new Node('SPAN', { [attribute]: attribute === 'inert' ? '' : 'true' });
          wrong.append(new Node('SPAN', {}, 'Thinking effort'), new Node('SPAN', {}, 'Pro'));
          expect(wrong.textContent).toBe('Thinking effortPro');
          // The current DOM is restored; only ordered childList records retain
          // the temporary composite's exact original header ancestry.
          const records: any[] = [];
          if (!foreign) {
            parent.children = []; original.parentElement = null;
            records.push({ type: 'childList', target: parent, addedNodes: [], removedNodes: [original] });
          }
          parent.append(wrong); records.push({ type: 'childList', target: parent, addedNodes: [wrong], removedNodes: [] });
          parent.children = parent.children.filter((node: any) => node !== wrong); wrong.parentElement = null; wrong.connected = false;
          records.push({ type: 'childList', target: parent, addedNodes: [], removedNodes: [wrong] });
          if (!foreign) {
            parent.append(original); records.push({ type: 'childList', target: parent, addedNodes: [original], removedNodes: [] });
          }
          pin.headerObserver.callback(records);
          expect(pin.invalidated === true).toBe(!foreign);
          const result = await f.run('verifyModel', { expectedModelChoice: choice('Instant') });
          if (foreign) expect(result.modelEvidence.selected).toEqual(choice('Instant'));
          else expect(result.error).toBe('model_mismatch');
          noSelection(f, picker);
        }
      });
      const pendingDisabledHeader = async (composite = true, attribute = 'disabled', requested = 'Instant', nativeBudget?: number, beforeSelection?: (f: any, picker: any, form: any) => void) => {
        const { f, picker } = setup(false, { closedCompositeHeader: composite, resetToPowerOnClose: true });
        picker.selected('Instant'); await f.run('inspect');
        const form = new Node('FORM'); form.append(f.composer, picker.trigger); f.body.append(form);
        if (attribute === 'property') picker.trigger.disabled = true;
        else picker.trigger.values[attribute] = attribute === 'aria-disabled' ? 'true' : '';
        picker.trigger.values['data-state'] = 'closed';
        beforeSelection?.(f, picker, form);
        const clocks: { milliseconds: number; expire: () => void }[] = [];
        const phases: string[] = [];
        f.window.webkit.messageHandlers.computaModelDiagnostic = { postMessage: (body: { phase: string }) => phases.push(body.phase) };
        let registered!: () => void;
        const registration = new Promise<void>(resolve => { registered = resolve; });
        f.window.webkit.messageHandlers.computaModelClock = { postMessage: (body: any) => new Promise(resolve => {
          clocks.push({ milliseconds: body.milliseconds, expire: () => resolve(true) }); registered();
        }) };
        const pending = f.run('selectModel', { modelChoice: choice(requested),
          operationID: '95e24632-2eb6-4cd6-b30f-17ab208c2fbd',
          ...(nativeBudget === undefined ? {} : { initialModelReadinessDeadlineEpochMilliseconds: Date.now() + nativeBudget }) });
        await Promise.race([registration, pending.then((result: any) => {
          throw new Error('Disabled initial picker returned before readiness wait: ' + result.error);
        })]);
        expect(picker.trigger.clicks).toBe(0); noSelection(f, picker);
        expect(clocks).toHaveLength(1); expect(clocks[0].milliseconds).toBeLessThanOrEqual(nativeBudget ?? 1_800);
        const wake = (records?: any[]) => { for (const observer of [...f.observers]) observer.callback(records || [
          { type: 'attributes', target: picker.trigger, attributeName: 'disabled', oldValue: '' }]); };
        const enable = () => { picker.trigger.disabled = false; delete picker.trigger.values.disabled; delete picker.trigger.values['aria-disabled']; wake(); };
        return { f, picker, form, clocks, phases, pending, wake, enable };
      };
      test('425 finite disabled composite header already enters the pinned readiness wait', async () => {
        for (const requested of ['Extra High', 'Instant']) {
          const x = await pendingDisabledHeader(true, 'aria-disabled', requested, 8_000, (_f, picker) => {
            picker.primary.text = 'Thinking effortInstant'; picker.primary.zeroRects = true;
            const svg = new Node('SVG'); svg.zeroRects = true; picker.trigger.append(svg);
            Object.defineProperty(picker.trigger, 'innerText', { configurable: true, get: () =>
              picker.trigger.getAttribute('aria-disabled') === 'true' ? 'Thinking effort\n\nInstant' : picker.primary.text });
          });
          expect(x.picker.trigger.innerText.length).toBe(24);
          expect(x.picker.trigger.textContent.length).toBe(22);
          expect(x.picker.primary.getClientRects()).toHaveLength(0);
          expect(x.picker.trigger.clicks).toBe(0);
          x.picker.selected(requested); x.enable(); const result = await x.pending;
          expect(result.selected).toBe(true); expect(result.modelEvidence.chatSelection.power.label).toBe(requested);
          expect(result.modelDiagnostic.chatHeader.readiness).toEqual({ startedDisabled: true, outcome: 'recognized', reason: null });
          noSelection(x.f, x.picker);
        }
      });
      test('initial disabled readiness diagnoses the original early guards without a clock or action', async () => {
        for (const condition of ['invalid_deadline', 'expired_deadline', 'over_budget', 'disabled_editor', 'hidden_editor',
          'multiple_editors', 'empty_paragraph', 'bare_br', 'draft', 'busy', 'submission', 'ancestor_limit', 'temporary_lost']) {
          const { f, picker } = setup(false, { closedCompositeHeader: true }); picker.selected('Instant'); await f.run('inspect');
          const form = new Node('FORM'); form.append(f.composer, picker.trigger); f.body.append(form);
          picker.trigger.values['aria-disabled'] = 'true'; picker.trigger.values['data-state'] = 'closed';
          let deadline: any = Date.now() + 8_000;
          if (condition === 'invalid_deadline') deadline = 'PRIVATE_INVALID_DEADLINE';
          if (condition === 'expired_deadline') deadline = Date.now() - 1;
          if (condition === 'over_budget') deadline = Date.now() + 20_000;
          if (condition === 'disabled_editor') f.composer.values['aria-disabled'] = 'true';
          if (condition === 'hidden_editor') f.composer.values.hidden = '';
          if (condition === 'multiple_editors') for (let i = 0; i < 4; i++) form.append(new Node('DIV', { id: 'prompt-textarea', contenteditable: 'true' }));
          if (condition === 'empty_paragraph') { f.composer.append(new Node('P', { dir: 'auto' })); Object.defineProperty(f.composer, 'innerText', { get: () => '\n' }); }
          if (condition === 'bare_br') { const p = new Node('P'); p.append(new Node('BR')); f.composer.append(p); Object.defineProperty(f.composer, 'innerText', { get: () => '\n' }); }
          if (condition === 'draft') f.composer.text = 'PRIVATE_UNSENT_DRAFT';
          if (condition === 'busy') f.body.append(new Node('BUTTON', { 'data-testid': 'stop-button' }, 'PRIVATE_STOP_TEXT'));
          if (condition === 'submission') f.world.__computaChatSubmissionState = {};
          if (condition === 'ancestor_limit') { let parent = f.body; for (let i = 0; i < 258; i++) { const next = new Node('DIV'); parent.append(next); parent = next; } parent.append(form); }
          if (condition === 'temporary_lost') f.temporary.connected = false;
          let clocks = 0; f.window.webkit.messageHandlers.computaModelClock = { postMessage: () => { clocks++; return Promise.resolve(true); } };
          const result = await f.run('selectModel', { modelChoice: choice('Extra High'),
            initialModelReadinessDeadlineEpochMilliseconds: deadline, operationID: '95e24632-2eb6-4cd6-b30f-17ab208c2fbd' });
          expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
          expect(result.modelDiagnostic.readStage).toBe('initial_trigger_disabled_rejected');
          const h = result.modelDiagnostic.chatHeader;
          const reason = condition.includes('deadline') || condition === 'over_budget' ? 'native_deadline'
            : ['disabled_editor', 'hidden_editor', 'multiple_editors'].includes(condition) ? 'composer_unavailable'
            : ['empty_paragraph', 'bare_br', 'draft'].includes(condition) ? 'composer_not_empty'
            : ['busy', 'submission'].includes(condition) ? 'passive_editor_changed'
            : condition === 'temporary_lost' ? 'fresh_context' : 'ancestor_limit';
          expect(h.readiness).toEqual({ startedDisabled: true, outcome: 'rejected', reason });
          if (reason === 'native_deadline') expect(h.initialReadiness.nativeDeadline).toBe(condition === 'invalid_deadline' ? 'invalid' : condition === 'expired_deadline' ? 'expired' : 'over_budget');
          if (condition === 'disabled_editor') expect(h.initialReadiness).toEqual({ nativeDeadline: 'within_budget', candidateCount: 1, physicalCount: 1, visibleCount: 1, enabledCount: 0 });
          if (condition === 'hidden_editor') expect(h.initialReadiness).toEqual({ nativeDeadline: 'within_budget', candidateCount: 1, physicalCount: 0, visibleCount: 0, enabledCount: 0 });
          if (condition === 'multiple_editors') expect(h.initialReadiness).toEqual({ nativeDeadline: 'within_budget', candidateCount: 3, physicalCount: 3, visibleCount: 3, enabledCount: 3 });
          if (condition === 'empty_paragraph') expect(h.initialReadiness.composer).toMatchObject({ rendered: 'line_feed', literalEmpty: true, childCount: 1, childTags: ['p'], soleParagraph: true, paragraphChildCount: 0, paragraphDir: 'auto', soleBR: false });
          if (condition === 'bare_br') expect(h.initialReadiness.composer).toMatchObject({ rendered: 'line_feed', literalEmpty: true, soleParagraph: true, paragraphChildCount: 1, soleBR: true, trailingBreak: false });
          if (condition === 'draft') expect(h.initialReadiness.composer).toMatchObject({ rendered: 'other', literalEmpty: false, childTags: ['text'] });
          expect(clocks).toBe(0); expect(picker.trigger.clicks).toBe(0); noSelection(f, picker, condition === 'draft' ? 'PRIVATE_UNSENT_DRAFT' : '');
          expect(JSON.stringify(result)).not.toContain('PRIVATE');
        }
      });
      test('rejected initial composer diagnostic visits only its first three child entries', async () => {
        const { f, picker } = setup(false, { closedCompositeHeader: true }); picker.selected('Instant'); await f.run('inspect');
        const form = new Node('FORM'); form.append(f.composer, picker.trigger); f.body.append(form);
        picker.trigger.values['aria-disabled'] = 'true'; f.composer.text = 'PRIVATE_DRAFT';
        const reads: number[] = [];
        const children = new Proxy({ length: 16_384 }, { get(target, key) {
          if (key === 'length') return target.length;
          if (typeof key !== 'string' || !/^[0-9]+$/.test(key)) throw new Error('No full collection traversal');
          const index = Number(key); reads.push(index);
          if (index > 2) throw new Error('Beyond bounded diagnostic children');
          return { nodeType: 3 };
        } });
        Object.defineProperty(f.composer, 'childNodes', { get: () => children });
        const result = await f.run('selectModel', { modelChoice: choice('Extra High'),
          initialModelReadinessDeadlineEpochMilliseconds: Date.now() + 8_000 });
        expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
        expect(result.modelDiagnostic.chatHeader.initialReadiness.composer).toMatchObject({ childCount: 3, childTags: ['text', 'text', 'text'] });
        expect(reads).toEqual([0, 1, 2]); expect(picker.trigger.clicks).toBe(0); noSelection(f, picker, 'PRIVATE_DRAFT');
        expect(JSON.stringify(result)).not.toContain('PRIVATE');
      });
      const deepReadinessAncestors = (f: any, picker: any, form: any, count: number) => {
        const union = () => {
          const nodes = new Set<any>();
          for (const held of [picker.trigger, f.composer]) for (let n = held; n; n = n.parentElement) nodes.add(n);
          return nodes;
        };
        const p = new Node('P'); p.append(new Node('BR', { class: 'ProseMirror-trailingBreak' }));
        f.composer.values.class = 'ProseMirror'; f.composer.append(p);
        Object.defineProperty(f.composer, 'innerText', { get: () => '\n' });
        const old = new Node('DIV', { id: 'prompt-textarea', contenteditable: 'true', hidden: '' }); form.append(old);
        let index = 0;
        while (union().size < count) {
          const held = index++ % 2 ? picker.trigger : f.composer;
          const parent = held.parentElement, wrapper = new Node('DIV'); parent.append(wrapper); wrapper.append(held);
        }
        expect(union().size).toBe(count);
        return union();
      };
      test('disabled readiness retains the complete shared ancestor union at65 and129 before full proof', async () => {
        for (const count of [65, 129]) for (const requested of ['Instant', 'Extra High']) {
          let nodes!: Set<any>;
          const x = await pendingDisabledHeader(true, 'aria-disabled', requested, 8_000, (f, picker, form) => {
            nodes = deepReadinessAncestors(f, picker, form, count);
          });
          const ancestorObserver = x.f.observers.find((o: any) => o.options?.childList === true && Object.keys(o.options).length === 1);
          expect(ancestorObserver).toBeDefined(); expect(nodes.size).toBe(count);
          expect(x.picker.trigger.clicks).toBe(0); x.picker.selected(requested); x.enable();
          const result = await x.pending;
          expect(result.selected).toBe(true); expect(result.modelEvidence.chatSelection.power.label).toBe(requested);
          expect(result.modelDiagnostic.chatHeader.readiness.outcome).toBe('recognized');
          expect(x.clocks[0].milliseconds).toBeLessThanOrEqual(8_000); noSelection(x.f, x.picker);
        }
      });
      test('disabled readiness retains256 ancestors only as a bounded passive wait without model authority', async () => {
        const x = await pendingDisabledHeader(true, 'aria-disabled', 'Extra High', 8_000,
          (f, picker, form) => deepReadinessAncestors(f, picker, form, 256));
        expect(x.picker.trigger.clicks).toBe(0); expect(x.f.world.__computaChatPresetPin).toBeUndefined();
        x.f.advanceTime(8_001); x.clocks[0].expire(); const result = await x.pending;
        expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
        expect(result.modelDiagnostic.chatHeader.readiness.reason).toBe('deadline');
        expect(x.clocks).toHaveLength(1); expect(x.picker.trigger.clicks).toBe(0); noSelection(x.f, x.picker);
      });
      test('disabled readiness rejects the257th union ancestor rather than observing a truncated path', async () => {
        const { f, picker } = setup(false, { closedCompositeHeader: true }); picker.selected('Instant'); await f.run('inspect');
        const form = new Node('FORM'); form.append(f.composer, picker.trigger); f.body.append(form);
        deepReadinessAncestors(f, picker, form, 257); picker.trigger.values['aria-disabled'] = 'true';
        let clocks = 0; f.window.webkit.messageHandlers.computaModelClock = { postMessage: () => { clocks++; return Promise.resolve(true); } };
        const result = await f.run('selectModel', { modelChoice: choice('Instant'),
          initialModelReadinessDeadlineEpochMilliseconds: Date.now() + 8_000, operationID: '95e24632-2eb6-4cd6-b30f-17ab208c2fbd' });
        expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
        expect(result.modelDiagnostic.chatHeader.readiness.reason).toBe('ancestor_limit');
        expect(clocks).toBe(0); expect(picker.trigger.clicks).toBe(0); noSelection(f, picker);
      });
      test('disabled readiness invalidates deep shared and document-root remove-and-restore history', async () => {
        for (const target of ['composer_parent', 'header_parent', 'shared_form', 'html']) {
          const x = await pendingDisabledHeader(true, 'aria-disabled', 'Extra High', 8_000,
            (f, picker, form) => deepReadinessAncestors(f, picker, form, 256));
          const node = target === 'composer_parent' ? x.f.composer.parentElement : target === 'header_parent'
            ? x.picker.trigger.parentElement : target === 'shared_form' ? x.form : x.f.document.documentElement;
          const parent = target === 'html' ? x.f.document : node.parentElement;
          const record = { type: 'childList', target: parent, removedNodes: [node], addedNodes: [node] };
          x.wake([record]); x.enable(); const result = await x.pending;
          expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
          expect(x.picker.trigger.clicks).toBe(0); noSelection(x.f, x.picker);
        }
      });
      test('native initial readiness budget observes late enabled Extra High before an independent complete picker proof', async () => {
        for (const requested of ['Extra High', 'Instant', 'Medium', 'High', 'Pro']) {
          const x = await pendingDisabledHeader(true, 'aria-disabled', requested, 8_000);
          expect(x.clocks[0].milliseconds).toBeGreaterThan(1_800);
          x.f.advanceTime(2_100); x.picker.selected(requested);
          expect(x.picker.trigger.clicks).toBe(0); noSelection(x.f, x.picker);
          x.enable(); const result = await x.pending;
          expect(result.selected).toBe(true); expect(result.modelEvidence.selected.key).toBe(choice(requested).key);
          expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
          expect(result.modelDiagnostic.chatHeader.readiness.outcome).toBe('recognized');
          expect(x.picker.trigger.clicks).toBe(1); noSelection(x.f, x.picker);
        }
      });
      test('native initial readiness ignores unrelated hydration while keeping relevant mutation limits', async () => {
        for (const relevant of [false, true]) {
          const x = await pendingDisabledHeader(true, 'aria-disabled', 'Instant', 8_000);
          const sidebar = new Node('DIV'); x.f.body.append(sidebar);
          const target = relevant ? x.f.composer : sidebar;
          // Deliver this batch to the new scoped readiness watchers. The
          // fixture's generic wake broadcasts to unrelated existing policies.
          const records = Array.from({ length: 65 }, () => ({ type: 'characterData', target }));
          for (const observer of x.f.observers) if (observer.options?.childList === true
            && (Object.keys(observer.options).length === 1 || observer.options.subtree === true
              && observer.options.characterData === true && observer.options.attributes === undefined
              && observer.options.characterDataOldValue === undefined)) observer.callback(records);
          x.f.advanceTime(2_100); x.enable(); const result = await x.pending;
          if (relevant) { expect(result.error).toBeDefined(); expect(x.picker.trigger.clicks).toBe(0); }
          else { expect(result.selected).toBe(true); expect(result.modelEvidence.selected).toEqual(choice('Instant')); }
          noSelection(x.f, x.picker);
        }
      });
      test('native initial readiness rejects malformed or renewed bounds without input or a clock', async () => {
        for (const value of ['late', NaN, Infinity, Date.now() - 1, Date.now() + 20_000, Date.now() + 5_000.5]) {
          const { f, picker } = setup(false, { closedCompositeHeader: true }); picker.selected('Instant');
          picker.trigger.values['aria-disabled'] = 'true'; let clocks = 0;
          f.window.webkit.messageHandlers.computaModelClock = { postMessage: () => { clocks++; return Promise.resolve(true); } };
          const result = await f.run('selectModel', { modelChoice: choice('Extra High'),
            initialModelReadinessDeadlineEpochMilliseconds: value, operationID: '95e24632-2eb6-4cd6-b30f-17ab208c2fbd' });
          expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
          expect(clocks).toBe(0); expect(picker.trigger.clicks).toBe(0); noSelection(f, picker);
        }
      });
      test('native initial readiness budget expires without actions and cannot renew a selection attempt', async () => {
        const x = await pendingDisabledHeader(true, 'aria-disabled', 'Extra High', 3_000);
        expect(x.phases).toContain('model_wait_initial_disabled');
        expect(x.clocks[0].milliseconds).toBeLessThanOrEqual(2_850);
        x.f.advanceTime(x.clocks[0].milliseconds); x.clocks[0].expire(); const result = await x.pending;
        expect(x.phases).toContain('model_wait_done');
        expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
        expect(result.modelDiagnostic.chatHeader.readiness.reason).toBe('deadline');
        x.enable(); expect((await x.f.run('selectModel', { modelChoice: choice('Extra High'),
          initialModelReadinessDeadlineEpochMilliseconds: Date.now() + 10_000 })).error).toBe('model_unverified');
        expect(x.clocks).toHaveLength(1); expect(x.picker.trigger.clicks).toBe(0); noSelection(x.f, x.picker);
      });
      test('native initial readiness budget cannot add a fresh full picker clock beyond its original deadline', async () => {
        const x = await pendingDisabledHeader(true, 'aria-disabled', 'Instant', 3_000);
        x.f.advanceTime(2_800); x.picker.trigger.onClick = () => {}; x.enable(); await microtasks();
        expect(x.clocks).toHaveLength(2); expect(x.clocks[1].milliseconds).toBeLessThanOrEqual(200);
        x.f.advanceTime(201); x.clocks[1].expire(); const result = await x.pending;
        expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
        expect(x.picker.trigger.clicks).toBe(1); noSelection(x.f, x.picker);
      });
      test('native initial readiness budget rejects changed composer and detached or ambiguous header before input', async () => {
        for (const mutation of ['draft', 'draft_then_restore', 'composer_replace', 'header_detach_restore', 'duplicate', 'parent', 'busy', 'owner', 'route']) {
          const x = await pendingDisabledHeader(true, 'aria-disabled', 'Extra High', 8_000);
          x.f.advanceTime(2_100);
          let records: any[] = [];
          if (mutation === 'draft') x.f.composer.text = 'PRIVATE_UNSENT_DRAFT';
          if (mutation === 'draft_then_restore') records = [{ type: 'characterData', target: x.f.composer }];
          if (mutation === 'composer_replace') {
            const replacement = new Node('DIV', { id: 'prompt-textarea', contenteditable: 'true' });
            x.f.composer.connected = false; x.form.append(replacement);
          }
          if (mutation === 'header_detach_restore') records = [{ type: 'childList', target: x.form,
            addedNodes: [x.picker.trigger], removedNodes: [x.picker.trigger] }];
          if (mutation === 'duplicate') x.f.body.append(new Node('BUTTON', { 'aria-label': 'Select ChatGPT model', 'aria-haspopup': 'menu' }, 'Thinking effort Instant'));
          if (mutation === 'parent') { const parent = new Node('DIV'); x.form.append(parent); parent.append(x.picker.trigger); }
          if (mutation === 'busy') x.f.body.append(new Node('BUTTON', { 'data-testid': 'stop-button' }, 'Stop'));
          if (mutation === 'owner') x.f.world.__computaModelOwner = 'PRIVATE_OTHER_OWNER';
          if (mutation === 'route') x.f.document.URL += '&changed=1';
          x.wake(records); x.enable(); const result = await x.pending;
          expect(result.error).toBeDefined(); expect(result.modelEvidence).toBeUndefined();
          expect(x.picker.trigger.clicks).toBe(0); noSelection(x.f, x.picker, mutation === 'draft' ? 'PRIVATE_UNSENT_DRAFT' : '');
        }
      });
      test('disabled initial picker waits without input then proves Instant from the complete current picker', async () => {
        for (const composite of [false, true]) for (const attribute of ['disabled', 'aria-disabled', 'property']) {
          const x = await pendingDisabledHeader(composite, attribute); x.enable();
          const result = await x.pending;
          expect(result.selected).toBe(true); expect(result.modelEvidence.selected).toEqual(choice('Instant'));
          expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
          expect(result.modelDiagnostic.chatHeader.readiness).toEqual({ startedDisabled: true, outcome: 'recognized', reason: null });
          expect(x.picker.trigger.clicks).toBe(1); noSelection(x.f, x.picker);
        }
      });

      test('disabled initial placeholder can hydrate any remembered preset before fresh picker proof', async () => {
        for (const remembered of ['Instant', 'Medium', 'High', 'Extra High', 'Pro']) {
          const x = await pendingDisabledHeader(true, 'property', 'Medium');
          x.picker.selected(remembered);
          x.wake([{ type: 'characterData', target: { nodeType: 3, parentElement: x.picker.primary,
            textContent: x.picker.primary.text }, oldValue: 'Thinking effort\n\nInstant' }]);
          expect(x.picker.trigger.clicks).toBe(0); noSelection(x.f, x.picker);
          x.enable();
          const result = await x.pending;
          expect(result.selected).toBe(true); expect(result.modelEvidence.selected).toEqual(choice('Medium'));
          expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
          expect(result.modelEvidence.chatSelection.power.label).toBe('Medium');
          const start = ['Instant', 'Medium', 'High', 'Extra High', 'Pro'].indexOf(remembered);
          expect(arrows(x.picker)).toHaveLength(Math.abs(start - 1));
          expect(arrows(x.picker).every((event: any) => event.key === (start < 1 ? 'ArrowRight' : 'ArrowLeft'))).toBe(true);
          expect(result.modelDiagnostic.chatHeader.readiness).toEqual({ startedDisabled: true, outcome: 'recognized', reason: null });
        }
      });

      test('a hydrated enabled header cannot replace contradictory or missing associated Power proof', async () => {
        for (const condition of ['disagreement', 'missing']) {
          const x = await pendingDisabledHeader(true, 'property', 'Medium');
          x.picker.selected('Medium');
          if (condition === 'disagreement') x.picker.slider.values['aria-valuenow'] = '0';
          else x.picker.slider.values['aria-valuemax'] = '5';
          x.enable();
          if (condition === 'missing') {
            await microtasks(); x.f.advanceTime(1_801); x.clocks.at(-1)!.expire();
          }
          const result = await x.pending;
          expect(result.error).toBeDefined(); expect(result.modelEvidence).toBeUndefined();
          expect(x.f.world.__computaChatPresetPin).toBeUndefined(); noSelection(x.f, x.picker);
          expect(x.picker.trigger.clicks).toBe(1);
        }
      });

      test('disabled initial picker enables before the existing mutable power selection can run', async () => {
        const x = await pendingDisabledHeader(true, 'property', 'High');
        preserveOpenPowerHeader(x.picker);
        const dispatch = x.picker.powerItem.onDispatch;
        x.picker.powerItem.onDispatch = (event: any) => {
          const previous = x.picker.primary.text; dispatch(event);
          if (!event.key?.startsWith('Arrow')) return;
          const next = ['Instant', 'Medium', 'High', 'Extra High', 'Pro'][Number(x.picker.slider.values['aria-valuenow'])];
          setImmediate(() => {
            x.picker.primary.text = 'Thinking effort\n\n' + next;
            x.wake([{ type: 'characterData', target: { nodeType: 3, parentElement: x.picker.primary,
              textContent: x.picker.primary.text }, oldValue: previous }]);
          });
        };
        expect(arrows(x.picker)).toHaveLength(0); x.enable();
        const result = await x.pending;
        expect(result.selected).toBe(true); expect(result.modelEvidence.selected).toEqual(choice('High'));
        expect(result.modelEvidence.chatSelection.power.key).toBe('high');
        expect(arrows(x.picker)).toHaveLength(2);
        expect(x.picker.familyOptions.every((node: any) => node.clicks === 0)).toBe(true);
        expect(x.f.composer.textContent).toBe(''); expect(x.f.world.__computaModelFirstSubmitted).toBeUndefined();
      });
      test('disabled initial picker timeout has zero effects and cannot start another selection clock', async () => {
        const x = await pendingDisabledHeader(); x.f.advanceTime(1_801); x.clocks[0].expire();
        const result = await x.pending;
        expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
        expect(result.modelDiagnostic.chatHeader.readiness).toEqual({ startedDisabled: true, outcome: 'rejected', reason: 'deadline' });
        x.enable();
        expect((await x.f.run('selectModel', { modelChoice: choice('Instant') })).error).toBe('model_unverified');
        expect(x.clocks).toHaveLength(1); expect(x.picker.trigger.clicks).toBe(0); noSelection(x.f, x.picker);
      });
      test('disabled initial picker enabling late spends the remaining original proof deadline', async () => {
        const x = await pendingDisabledHeader(); x.f.advanceTime(1_700); x.picker.trigger.onClick = () => {};
        x.enable(); await microtasks();
        expect(x.clocks).toHaveLength(2); expect(x.clocks[1].milliseconds).toBeLessThanOrEqual(100);
        x.f.advanceTime(101); x.clocks[1].expire();
        const result = await x.pending;
        expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
        expect(x.picker.trigger.clicks).toBe(1); noSelection(x.f, x.picker);
      });
      test('disabled initial picker wake rejects changed page header trigger form and attempt state', async () => {
        for (const condition of ['unknown', 'replacement', 'owner', 'route', 'origin', 'frame', 'form',
          'hidden', 'inert', 'label', 'popup', 'duplicate', 'open', 'pin', 'action', 'work']) {
          const x = await pendingDisabledHeader();
          if (condition === 'unknown') x.picker.primary.text = 'PRIVATE_UNKNOWN_HEADER';
          if (condition === 'replacement') x.picker.replaceTrigger();
          if (condition === 'owner') x.f.world.__computaModelOwner = 'PRIVATE_FOREIGN_OWNER';
          if (condition === 'route') x.f.document.URL = 'https://chatgpt.com/c/unowned';
          if (condition === 'origin') x.f.location.origin = 'https://example.invalid';
          if (condition === 'frame') x.f.window.top = {};
          if (condition === 'form') { const other = new Node('FORM'); other.append(x.picker.trigger); x.f.body.append(other); }
          if (condition === 'hidden') x.picker.trigger.values.hidden = '';
          if (condition === 'inert') x.picker.trigger.values.inert = '';
          if (condition === 'label') x.picker.trigger.values['aria-label'] = 'Unknown picker';
          if (condition === 'popup') x.picker.trigger.values['aria-haspopup'] = 'listbox';
          if (condition === 'duplicate') x.f.body.append(new Node('BUTTON', { ...x.picker.trigger.values }));
          if (condition === 'open') x.picker.trigger.values['aria-expanded'] = 'true';
          if (condition === 'pin') x.f.world.__computaChatPresetPin = {};
          if (condition === 'action') x.f.world.__computaModelSelection.powerEvents = 1;
          if (condition === 'work') { x.f.workMode.values['aria-pressed'] = 'true'; x.f.chatMode.values['aria-pressed'] = 'false'; }
          x.wake(); x.picker.primary.text = 'Thinking effort\n\nInstant'; x.enable();
          const result = await x.pending;
          expect(result.error).toBeDefined(); expect(result.modelEvidence).toBeUndefined();
          expect(x.picker.trigger.clicks).toBe(0); noSelection(x.f, x.picker);
          expect(JSON.stringify(result)).not.toContain('PRIVATE');
        }
      });
      test('disabled selection readiness rejects unknown generic readonly and retained proof while discovery stays pending', async () => {
        for (const condition of ['unknown', 'generic', 'discovery', 'readonly', 'retained']) {
          const { f, picker } = setup(false, { closedCompositeHeader: true }); picker.selected('Instant');
          if (condition === 'retained') expect((await f.run('selectModel', { modelChoice: choice('Instant') })).selected).toBe(true);
          const opens = picker.trigger.clicks;
          if (condition === 'unknown') picker.primary.text = 'PRIVATE_UNKNOWN_HEADER';
          if (condition === 'generic') picker.primary.text = 'Thinking effort';
          picker.trigger.disabled = true;
          let clocks = 0;
          f.window.webkit.messageHandlers.computaModelClock = { postMessage: () => { clocks++; return Promise.resolve(true); } };
          const result = await f.run(condition === 'discovery' ? 'discoverModels' : condition === 'readonly' ? 'verifyModel' : 'selectModel',
            { modelChoice: choice('Instant'), ...(condition === 'readonly' ? { expectedModelChoice: choice('Instant') } : {}),
              operationID: '95e24632-2eb6-4cd6-b30f-17ab208c2fbd' });
          if (condition === 'discovery') {
            expect(result.pending).toBe(true); expect(result.error).toBeUndefined();
            expect(f.world.__computaModelDiscovery).toBeUndefined();
          } else expect(result.error).toBeDefined();
          expect(result.modelEvidence).toBeUndefined();
          expect(result.modelDiagnostic?.chatHeader?.readiness).toBeUndefined();
          expect(clocks).toBe(0); expect(picker.trigger.clicks).toBe(opens); noSelection(f, picker);
          expect(JSON.stringify(result)).not.toContain('PRIVATE');
        }
      });

      const pendingEmptyHeader = async (generic = false) => {
        const { f, picker } = setup(false, { closedGenericHeader: generic, resetToPowerOnClose: true });
        picker.selected('Instant'); picker.primary.text = '';
        const clocks: { milliseconds: number; expire: () => void }[] = [];
        let registered!: () => void;
        const registration = new Promise<void>(resolve => { registered = resolve; });
        f.window.webkit.messageHandlers.computaModelClock = { postMessage: (body: any) => new Promise(resolve => {
          clocks.push({ milliseconds: body.milliseconds, expire: () => resolve(true) }); registered();
        }) };
        const pending = f.run('selectModel', { modelChoice: choice('Instant'),
          operationID: '95e24632-2eb6-4cd6-b30f-17ab208c2fbd' });
        await registration;
        expect(picker.trigger.clicks).toBe(0); noSelection(f, picker);
        expect(clocks).toHaveLength(1); expect(clocks[0].milliseconds).toBeLessThanOrEqual(1_800);
        const wake = () => { for (const observer of [...f.observers]) observer.callback([
          { type: 'childList', target: picker.primary, addedNodes: [], removedNodes: [] }]); };
        return { f, picker, clocks, pending, wake };
      };
      test('an empty initial header waits without input then requires full canonical or generic menu proof', async () => {
        for (const generic of [false, true]) {
          const x = await pendingEmptyHeader(generic);
          x.picker.primary.text = generic ? 'Thinking effort' : 'Instant'; x.wake();
          const result = await x.pending;
          expect(result.selected).toBe(true); expect(result.modelEvidence.selected).toEqual(choice('Instant'));
          expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
          expect(result.modelDiagnostic.chatHeader.readiness).toEqual({ startedEmpty: true, outcome: 'recognized', reason: null });
          expect(x.picker.trigger.clicks).toBe(generic ? 2 : 1); noSelection(x.f, x.picker);
        }
      });
      test('empty initial header timeout never opens the picker or renews the proof deadline', async () => {
        const empty = await pendingEmptyHeader();
        empty.f.advanceTime(1_801); empty.clocks[0].expire();
        const timeout = await empty.pending;
        expect(timeout.error).toBe('model_unverified'); expect(timeout.modelEvidence).toBeUndefined();
        expect(timeout.modelDiagnostic.chatHeader.readiness).toEqual({ startedEmpty: true, outcome: 'rejected', reason: 'deadline' });
        expect(empty.picker.trigger.clicks).toBe(0); noSelection(empty.f, empty.picker);
        const late = await pendingEmptyHeader();
        late.f.advanceTime(1_700); late.picker.trigger.onClick = () => {};
        late.picker.primary.text = 'Instant'; late.wake(); await microtasks();
        expect(late.clocks).toHaveLength(2); expect(late.clocks[1].milliseconds).toBeLessThanOrEqual(100);
        late.f.advanceTime(101); late.clocks[1].expire();
        expect((await late.pending).error).toBe('model_unverified');
        expect(late.picker.trigger.clicks).toBe(1); noSelection(late.f, late.picker);
      });
      test('empty header wake rejects unknown text identity ownership ambiguity and new effects immediately', async () => {
        for (const condition of ['unknown', 'replacement', 'owner', 'disabled', 'ambiguous', 'open', 'pin', 'action']) {
          const x = await pendingEmptyHeader();
          if (condition === 'unknown') x.picker.primary.text = 'PRIVATE_UNKNOWN_HEADER';
          if (condition === 'replacement') x.picker.replaceTrigger();
          if (condition === 'owner') x.f.world.__computaModelOwner = 'PRIVATE_FOREIGN_OWNER';
          if (condition === 'disabled') x.picker.trigger.disabled = true;
          if (condition === 'ambiguous') x.f.body.append(new Node('BUTTON', { ...x.picker.trigger.values }));
          if (condition === 'open') x.picker.trigger.values['aria-expanded'] = 'true';
          if (condition === 'pin') x.f.world.__computaChatPresetPin = {};
          if (condition === 'action') x.f.world.__computaModelSelection.powerEvents = 1;
          x.wake();
          // An invalid observed wake is terminal even if a later frame restores text.
          x.picker.primary.text = 'Instant'; x.wake();
          const result = await x.pending;
          expect(result.error).toBeDefined(); expect(result.modelEvidence).toBeUndefined();
          expect(result.modelDiagnostic.chatHeader.readiness.outcome).toBe('rejected');
          expect(result.modelDiagnostic.chatHeader.readiness.reason).toBe(condition === 'unknown' ? 'unknown_header'
            : condition === 'owner' ? 'ownership_changed' : 'state_changed');
          expect(x.picker.trigger.clicks).toBe(0); noSelection(x.f, x.picker);
          expect(JSON.stringify(result)).not.toContain('PRIVATE');
        }
      });
      test('empty readonly discovery and pinned headers never receive the initial mutable hydration wait', async () => {
        for (const condition of ['discovery', 'readonly', 'pinned']) {
          const { f, picker } = setup();
          if (condition === 'pinned') expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
          const opens = picker.trigger.clicks; picker.primary.text = '';
          let clocks = 0;
          f.window.webkit.messageHandlers.computaModelClock = { postMessage: () => { clocks++; return Promise.resolve(true); } };
          const result = await f.run(condition === 'discovery' ? 'discoverModels' : condition === 'pinned' ? 'selectModel' : 'verifyModel',
            { ...(condition === 'discovery' ? {} : { modelChoice: choice(initial), expectedModelChoice: choice(initial) }),
              operationID: '95e24632-2eb6-4cd6-b30f-17ab208c2fbd' });
          expect(result.error).toBeDefined(); expect(result.modelEvidence).toBeUndefined();
          expect(result.modelDiagnostic?.chatHeader?.readiness).toBeUndefined();
          expect(clocks).toBe(0); expect(picker.trigger.clicks).toBe(opens); noSelection(f, picker);
        }
      });
      test('header diagnostics distinguish rendered hidden and oversized text without exporting content', async () => {
        const { f, picker } = setup();
        Object.defineProperty(picker.trigger, 'innerText', { configurable: true, get: () => '' });
        picker.primary.text = 'Instant';
        const hidden = (await f.run('modelDiagnostic')).modelDiagnostic.chatHeader.textShape;
        expect(hidden.innerText).toMatchObject({ present: true, empty: true, length: 0, canonicalOrdinal: null });
        expect(hidden.textContent).toMatchObject({ empty: false, canonicalOrdinal: 0 });
        picker.primary.text = '\u0344'.repeat(512); // NFC expands this combining character.
        expect((await f.run('modelDiagnostic')).modelDiagnostic.chatHeader.textShape.textContent.normalizedLength).toBe(512);
        picker.primary.text = 'PRIVATE_HEADER_CANARY'.repeat(200);
        for (let index = 0; index < 40; index++) picker.trigger.append(new Node('SPAN', {}, 'PRIVATE_CHILD_CANARY'));
        const diagnostic = (await f.run('modelDiagnostic')).modelDiagnostic;
        expect(diagnostic.chatHeader.textShape.textContent).toMatchObject({ length: 513, normalizedLength: null, over128: true });
        expect(diagnostic.chatHeader.textShape.childCount).toBe(33);
        expect(diagnostic.chatHeader.textShape.children).toHaveLength(4);
        expect(JSON.stringify(diagnostic)).not.toContain('PRIVATE');
        expect(JSON.stringify(diagnostic).length).toBeLessThanOrEqual(8_192);
        expect(picker.trigger.clicks).toBe(0); noSelection(f, picker);
      });
      test('generic closed chrome discovers actual power and verifies fresh family then Power before pinning', async () => {
        const behavior = { closedGenericHeader: true, resetToPowerOnClose: true };
        const discovery = setup(false, behavior); discovery.picker.selected('High');
        const found = await discovery.f.run('discoverModels');
        expect(found.modelEvidence.chatSelection.power).toEqual({ key: 'high', label: 'High' });
        expect(found.modelEvidence.chatSelection.family.key).toBe('GPT-6');
        expect(found.modelChoices).toHaveLength(5); noSelection(discovery.f, discovery.picker);
        expect(discovery.picker.trigger.clicks).toBe(2);
        const { f, picker } = setup(false, behavior);
        expect((await f.run('modelDiagnostic')).modelDiagnostic.chatHeader).toMatchObject({
          canonicalRecognized: false, openPresentationRecognized: true, closed: true, ordinal: null });
        const selected = await f.run('selectModel', { modelChoice: choice(target) });
        expect(selected.selected).toBe(true); expect(selected.modelEvidence.selected).toEqual(choice(target));
        expect(selected.modelEvidence.chatSelection.power.key).toBe('high');
        expect(arrows(picker)).toHaveLength(1); expect(picker.trigger.clicks).toBe(2);
        const pin = f.world.__computaChatPresetPin;
        expect(pin.genericHeaderVerified).toBe(picker.trigger); expect(pin.controls.has(picker.slider)).toBe(true);
        expect(picker.primary.text).toBe('Thinking effort');
        const checked = await f.run('verifyModel', { expectedModelChoice: choice(target) });
        expect(checked.modelEvidence.selected).toEqual(choice(target)); expect(picker.trigger.clicks).toBe(4);
        expect(arrows(picker)).toHaveLength(1); expect(picker.familyOptions.every((node: any) => node.clicks === 0)).toBe(true);
      });
      test('generic chrome cannot replace missing ambiguous disabled or foreign Power and family proof', async () => {
        for (const condition of ['missing_power', 'disabled_power', 'ambiguous_power', 'foreign_menu', 'ambiguous_family']) {
          const { f, picker } = setup(false, { closedGenericHeader: true, resetToPowerOnClose: true });
          if (condition === 'missing_power') picker.slider.values.hidden = '';
          if (condition === 'disabled_power') picker.powerItem.values['aria-disabled'] = 'true';
          if (condition === 'ambiguous_power') picker.powerItem.append(new Node('SPAN', { ...picker.slider.values }));
          if (condition === 'foreign_menu') picker.trigger.values['aria-controls'] = 'unassociated';
          if (condition === 'ambiguous_family') picker.familyOptions[2].values['aria-checked'] = 'true';
          const result = await expire(f, f.run('selectModel', { modelChoice: choice(initial) }));
          expect(result.error).toBeDefined(); expect(result.modelEvidence).toBeUndefined();
          expect(f.world.__computaChatPresetPin).toBeUndefined(); noSelection(f, picker);
        }
      });
      test('generic closed chrome rejects a family-induced power reset without repairing or retrying', async () => {
        const { f, picker } = setup(false, { closedGenericHeader: true, resetToPowerOnClose: true });
        picker.selected('GPT-5.5');
        const choose = picker.familyOptions[0].onClick;
        picker.familyOptions[0].onClick = () => { choose(); picker.selected('Pro'); };
        const result = await f.run('selectModel', { modelChoice: choice(initial) });
        expect(result.error).toBe('model_mismatch'); expect(result.modelEvidence).toBeUndefined();
        expect(picker.familyOptions[0].clicks).toBe(1); expect(arrows(picker)).toHaveLength(0);
        expect(picker.trigger.clicks).toBe(2); expect(f.world.__computaChatPresetPin).toBeUndefined();
      });
      test('generic family-only reopening fails closed without inventing a Back action', async () => {
        const { f, picker } = setup(false, { closedGenericHeader: true });
        const result = await f.run('selectModel', { modelChoice: choice(initial) });
        expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
        expect(picker.trigger.clicks).toBe(2); noSelection(f, picker);
        expect(f.world.__computaChatPresetPin).toBeUndefined();
      });
      test('generic header proof catches later power drift and only transfers a remount after fresh menu proof', async () => {
        for (const condition of ['unchanged', 'power_drift', 'family_drift', 'owner_changed']) {
          const { f, picker } = setup(false, { closedGenericHeader: true, resetToPowerOnClose: true });
          expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
          const pin = f.world.__computaChatPresetPin, old = picker.replaceTrigger();
          if (condition === 'power_drift') picker.selected('Pro');
          if (condition === 'family_drift') picker.selected('GPT-5.5');
          if (condition === 'owner_changed') f.world.__computaModelOwner = 'PRIVATE_FOREIGN_OWNER';
          const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
          if (condition === 'unchanged') {
            expect(result.modelEvidence.selected).toEqual(choice(initial));
            expect(pin.headerTrigger).toBe(picker.trigger); expect(pin.genericHeaderVerified).toBe(picker.trigger);
            expect(picker.trigger.clicks).toBe(2);
          } else {
            expect(result.error).toBeDefined(); expect(result.modelEvidence).toBeUndefined(); expect(pin.headerTrigger).toBe(old);
          }
          noSelection(f, picker); expect(JSON.stringify(result)).not.toContain('PRIVATE_FOREIGN_OWNER');
        }
      });
      test('a disconnected header remount rebinds only after fresh readonly family and power proof', async () => {
        const { f, picker } = setup();
        expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
        const pin = f.world.__computaChatPresetPin, selection = pin.selection, previous = picker.replaceTrigger();
        const replacement = picker.trigger, open = replacement.onClick, close = picker.menu.onDispatch;
        let provedFamily = false, closedAfterProof = false;
        replacement.onClick = () => {
          expect(pin.headerTrigger).toBe(previous); open();
          provedFamily = picker.familyOptions[0].values['aria-checked'] === 'true' && !picker.familyView.values.hidden;
        };
        picker.menu.onDispatch = (event: any) => {
          expect(pin.headerTrigger).toBe(previous); expect(provedFamily).toBe(true);
          close(event); closedAfterProof = true;
        };
        const beforePower = arrows(picker).length, beforeFamily = picker.familyOptions.map((node: any) => node.clicks);
        const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
        expect(result.modelEvidence.selected).toEqual(choice(initial)); expect(closedAfterProof).toBe(true);
        expect(f.world.__computaChatPresetPin).toBe(pin); expect(pin.selection).toBe(selection);
        expect(pin.headerTrigger).toBe(replacement); expect(pin.invalidated).toBeUndefined();
        expect(replacement.clicks).toBe(1); expect(arrows(picker)).toHaveLength(beforePower);
        expect(picker.familyOptions.map((node: any) => node.clicks)).toEqual(beforeFamily);
        replacement.onClick = open; picker.menu.onDispatch = close;
        expect((await f.run('verifyModel', { expectedModelChoice: choice(initial) })).modelEvidence.selected).toEqual(choice(initial));
        expect(pin.headerTrigger).toBe(replacement); noSelection(f, picker);
      });
      test('header remount rejects a connected old header and different or unverifiable family and power', async () => {
        for (const condition of ['connected', 'connected_hidden', 'wrong_power', 'unknown_power', 'wrong_family']) {
          const { f, picker } = setup();
          expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
          const pin = f.world.__computaChatPresetPin;
          const old = picker.replaceTrigger(!condition.startsWith('connected'));
          if (condition === 'connected_hidden') old.values.hidden = '';
          if (condition === 'wrong_power') picker.selected('High');
          if (condition === 'unknown_power') picker.primary.text = 'PRIVATE UNKNOWN';
          if (condition === 'wrong_family') picker.selected('GPT-5.5');
          const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
          expect(['model_mismatch', 'model_unverified']).toContain(result.error); expect(result.modelEvidence).toBeUndefined();
          expect(pin.headerTrigger).toBe(old); expect(JSON.stringify(result)).not.toContain('PRIVATE UNKNOWN');
          expect(picker.trigger.clicks).toBe(condition === 'wrong_family' ? 1 : 0); noSelection(f, picker);
        }
      });
      test('a provisional remount cannot adopt another replacement or a reconnected old header during proof', async () => {
        for (const condition of ['replace_again', 'reconnect_old', 'foreign_route', 'owner_changed']) {
          const { f, picker } = setup();
          expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
          const pin = f.world.__computaChatPresetPin, old = picker.replaceTrigger(), candidate = picker.trigger;
          const open = candidate.onClick;
          candidate.onClick = () => {
            open();
            if (condition === 'replace_again') picker.replaceTrigger();
            if (condition === 'reconnect_old') { old.connected = true; old.values.hidden = ''; f.body.append(old); }
            if (condition === 'foreign_route') f.document.URL = 'https://chatgpt.com/c/foreign';
            if (condition === 'owner_changed') f.world.__computaModelOwner = 'PRIVATE_OTHER_OWNER';
          };
          const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
          expect(['model_mismatch', 'document_changed']).toContain(result.error); expect(result.modelEvidence).toBeUndefined();
          expect(pin.headerTrigger).toBe(old); expect(candidate.clicks).toBe(1); noSelection(f, picker);
          expect(JSON.stringify(result)).not.toContain('PRIVATE_OTHER_OWNER');
        }
      });
      test('remount never clears previous header or semantic drift even after the visible selection is restored', async () => {
        for (const reason of ['header_mutation', 'semantic_mutation', 'header_replaced']) {
          const { f, picker } = setup();
          expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
          const pin = f.world.__computaChatPresetPin;
          if (reason === 'header_mutation') pin.headerObserver.callback([{ type: 'characterData',
            target: { nodeType: 3, parentElement: picker.primary, textContent: 'Medium' }, oldValue: 'High' }]);
          else if (reason === 'semantic_mutation') pin.semanticObserver.callback([{ type: 'attributes',
            target: picker.familyOptions[0], attributeName: 'aria-checked', oldValue: 'false' }]);
          else { pin.invalidated = true; pin.invalidationReason = reason; }
          const old = picker.replaceTrigger();
          const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
          expect(result.error).toBe('model_mismatch'); expect(result.modelEvidence).toBeUndefined();
          expect(pin.headerTrigger).toBe(old); expect(result.modelDiagnostic.chatPin.invalidationReason).toBe(reason);
          expect(picker.trigger.clicks).toBe(0); noSelection(f, picker);
        }
      });
      test('remount drains undelivered old header and semantic negatives without consuming shared notifications', async () => {
        for (const kind of ['header', 'semantic']) {
          const { f, picker } = setup();
          expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
          const pin = f.world.__computaChatPresetPin, primary = picker.primary, old = picker.replaceTrigger();
          let drained = false;
          const pending = kind === 'header' ? pin.headerObserver : pin.semanticObserver;
          pending.takeRecords = () => {
            if (drained) return []; drained = true;
            return kind === 'header' ? [{ type: 'characterData', target: { nodeType: 3, parentElement: primary,
              textContent: 'Medium' }, oldValue: 'High' }] : [{ type: 'attributes', target: picker.familyOptions[0],
              attributeName: 'aria-checked', oldValue: 'false' }];
          };
          f.world.__computaModelSignal.observer.takeRecords = () => { throw new Error('must not drain shared product or wake records'); };
          const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
          expect(result.error).toBe('model_mismatch'); expect(result.modelEvidence).toBeUndefined(); expect(drained).toBe(true);
          expect(pin.headerTrigger).toBe(old); expect(picker.trigger.clicks).toBe(0); noSelection(f, picker);
        }
      });
      test('remount commit drains replacement header and semantic changes queued at close acknowledgment', async () => {
        for (const kind of ['header', 'semantic']) {
          const { f, picker } = setup();
          expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
          const pin = f.world.__computaChatPresetPin, old = picker.replaceTrigger(), observersBefore = f.observers.length;
          const close = picker.menu.onDispatch; let drained = false;
          picker.menu.onDispatch = (event: any) => {
            close(event);
            const pending = kind === 'header'
              ? f.observers.slice(observersBefore).find((observer: any) => observer.options?.characterDataOldValue)
              : pin.semanticObserver;
            pending.takeRecords = () => {
              if (drained) return []; drained = true;
              return kind === 'header' ? [{ type: 'characterData', target: { nodeType: 3, parentElement: picker.primary,
                textContent: 'Medium' }, oldValue: 'High' }] : [{ type: 'attributes', target: picker.familyOptions[0],
                attributeName: 'aria-checked', oldValue: 'false' }];
            };
          };
          const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
          expect(result.error).toBe('model_mismatch'); expect(result.modelEvidence).toBeUndefined(); expect(drained).toBe(true);
          expect(pin.headerTrigger).toBe(old); expect(picker.trigger.clicks).toBe(1);
          expect(result.modelDiagnostic.chatPin.invalidationReason).toBe(kind === 'header' ? 'header_mutation' : 'semantic_mutation');
          noSelection(f, picker);
        }
      });
      test('pin diagnostics preserve the first finite rejection cause without changing admission', async () => {
        for (const reason of ['header_replaced', 'header_mutation', 'semantic_mutation', 'PRIVATE_PAGE_CANARY']) {
          const { f, picker } = setup();
          expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
          const pin = f.world.__computaChatPresetPin;
          pin.invalidated = true; pin.invalidationReason = reason;
          const opens = picker.trigger.clicks;
          const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
          expect(result.error).toBe('model_mismatch'); expect(result.modelEvidence).toBeUndefined();
          expect(result.modelDiagnostic.chatPin).toEqual({ present: true, invalidated: true,
            invalidationReason: reason === 'PRIVATE_PAGE_CANARY' ? null : reason,
            sameHeader: true, headerConnected: true, semantic: null });
          expect(JSON.stringify(result)).not.toContain('PRIVATE_PAGE_CANARY');
          expect(picker.trigger.clicks).toBe(opens); noSelection(f, picker);
        }
      });
      test('closed header and active Power ordinal must agree before fresh input', async () => {
        const { f, picker } = setup(); picker.slider.values['aria-valuenow'] = '0';
        const result = await f.run('selectModel', { modelChoice: choice(target) });
        expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined(); noSelection(f, picker);
      });
      test('a final closed canonical power change cannot repair or qualify fresh selection', async () => {
        const { f, picker } = setup(); const close = picker.menu.onDispatch;
        picker.menu.onDispatch = (event: any) => { close(event); picker.primary.text = 'Medium'; };
        const result = await f.run('selectModel', { modelChoice: choice(target) });
        expect(result.error).toBe('model_mismatch'); expect(result.modelEvidence).toBeUndefined();
        expect(arrows(picker)).toHaveLength(1); expect(picker.trigger.clicks).toBe(1);
        expect(f.composer.textContent).toBe(''); expect(f.world.__computaModelFirstSubmitted).toBeUndefined();
      });
      test('canonical closed header change and restoration latches across callbacks and rejects responses', async () => {
        const { f, picker } = setup(); expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
        picker.primary.text = 'High\n'; picker.primary.text = ' Medium\n';
        for (const observer of f.observers) observer.callback([{ type: 'characterData',
          target: { nodeType: 3, parentElement: picker.primary }, oldValue: ' High\n' }]);
        expect(f.world.__computaChatPresetPin.invalidated).toBe(true);
        expect(f.world.__computaChatPresetPin.invalidationReason).toBe('header_mutation');
        const opens = picker.trigger.clicks;
        for (const action of ['verifyModel', 'prepare', 'inspect', 'submit']) {
          const result = await f.run(action, { expectedModelChoice: choice(initial), prompt: 'PRIVATE NEVER SEND' });
          expect(result.error).toBe('model_mismatch'); expect(result.text).toBeUndefined(); expect(result.submitted).toBeUndefined();
        }
        expect(picker.trigger.clicks).toBe(opens); noSelection(f, picker);
      });
      test('header child replacement latches wrong canonical power while foreign text never grants authority', async () => {
        for (const foreign of [true, false]) {
          const { f, picker } = setup(); expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
          const wrong = new Node('SPAN', {}, 'High');
          for (const observer of f.observers) observer.callback([{ type: 'childList',
            target: foreign ? f.answer : picker.trigger, addedNodes: [wrong], removedNodes: [] }]);
          expect(f.world.__computaChatPresetPin.invalidated === true).toBe(!foreign);
          const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
          if (foreign) expect(result.modelEvidence.selected).toEqual(choice(initial)); else expect(result.error).toBe('model_mismatch');
          noSelection(f, picker);
        }
      });
      test('nested header drift restored and detached in one batch retains its historical lineage', async () => {
        for (const drift of [false, true]) {
          const { f, picker } = setup(); expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
          const original = picker.primary, wrapper = new Node('SPAN'), inner = new Node('SPAN', {}, 'Medium');
          const value: any = { nodeType: 3, parentElement: inner, textContent: 'Medium' };
          Object.defineProperty(inner, 'childNodes', { get: () => value.parentElement === inner ? [value] : [] });
          const records: any[] = [];
          const remove = (parent: any, child: any) => {
            parent.children = parent.children.filter((node: any) => node !== child); child.parentElement = null;
            records.push({ type: 'childList', target: parent, addedNodes: [], removedNodes: [child] });
          };
          remove(picker.trigger, original); picker.trigger.append(wrapper);
          records.push({ type: 'childList', target: picker.trigger, addedNodes: [wrapper], removedNodes: [] });
          wrapper.append(inner); records.push({ type: 'childList', target: wrapper, addedNodes: [inner], removedNodes: [] });
          if (drift) {
            inner.text = value.textContent = 'High'; records.push({ type: 'characterData', target: value, oldValue: 'Medium' });
            inner.text = value.textContent = 'Medium'; records.push({ type: 'characterData', target: value, oldValue: 'High' });
          }
          inner.text = ''; value.parentElement = null;
          records.push({ type: 'childList', target: inner, addedNodes: [], removedNodes: [value] });
          remove(wrapper, inner); remove(picker.trigger, wrapper); picker.trigger.append(original);
          records.push({ type: 'childList', target: picker.trigger, addedNodes: [original], removedNodes: [] });
          for (const observer of f.observers) observer.callback(records);
          expect(f.world.__computaChatPresetPin.invalidated === true).toBe(drift);
          const opens = picker.trigger.clicks;
          const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
          if (drift) { expect(result.error).toBe('model_mismatch'); expect(result.modelEvidence).toBeUndefined(); expect(picker.trigger.clicks).toBe(opens); }
          else expect(result.modelEvidence.selected).toEqual(choice(initial));
          noSelection(f, picker);
        }
        const outside = setup(), show = outside.picker.secondary.onClick;
        outside.picker.secondary.onClick = () => {
          show();
          const churn = Array.from({ length: 513 }, () => ({ type: 'childList', target: outside.f.answer,
            addedNodes: [new Node('SPAN', {}, 'High')], removedNodes: [] }));
          // Only document-wide observers receive unrelated response churn.
          for (const observer of outside.f.observers) if (observer.options?.attributes === true) observer.callback(churn);
        };
        expect((await outside.f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
        noSelection(outside.f, outside.picker);

        for (const overflow of ['records', 'children', 'text', 'ancestry']) {
          const { f, picker } = setup(); expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
          let records: any[];
          if (overflow === 'records') records = Array.from({ length: 513 }, () => ({ type: 'childList',
            target: picker.trigger, addedNodes: [], removedNodes: [] }));
          else if (overflow === 'children') records = [{ type: 'childList', target: picker.trigger,
            addedNodes: Array.from({ length: 129 }, () => new Node('SPAN')), removedNodes: [] }];
          else if (overflow === 'text') records = [{ type: 'childList', target: picker.trigger,
            addedNodes: [new Node('SPAN', {}, 'x'.repeat(129))], removedNodes: [] }];
          else {
            const root = new Node('SPAN'); let deepest = root;
            for (let depth = 0; depth < 65; depth++) { const child = new Node('SPAN'); deepest.append(child); deepest = child; }
            const value = { nodeType: 3, parentElement: deepest, textContent: 'Medium' };
            records = [{ type: 'childList', target: picker.trigger, addedNodes: [root], removedNodes: [] },
              { type: 'characterData', target: value, oldValue: 'Medium' },
              { type: 'childList', target: picker.trigger, addedNodes: [], removedNodes: [root] }];
          }
          f.world.__computaChatPresetPin.headerObserver.callback(records);
          expect(f.world.__computaChatPresetPin.invalidated).toBe(true);
          const opens = picker.trigger.clicks;
          const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
          expect(result.error).toBe('model_mismatch'); expect(result.modelEvidence).toBeUndefined(); expect(picker.trigger.clicks).toBe(opens);
          noSelection(f, picker);
        }
      });
      test('all five owned response choices survive disconnected remembered-Family reopening without Power input', async () => {
        for (const label of ['Instant', 'Medium', 'High', 'Extra High', 'Pro']) {
          const { f, picker } = setup(true); picker.selected(label);
          const first = await f.run('inspect', { expectedModelChoice: choice(label) });
          expect(first.modelEvidence.selected).toEqual(choice(label)); expect(first.answerComplete).toBe(true);
          expect(picker.menu.isConnected).toBe(false); expect(picker.primary.text).toBe(label);
          const secondaryClicks = picker.secondary.clicks;
          f.appendUser('Second owned fixture user');
          const article = new Node('ARTICLE', { 'data-turn': 'assistant' });
          const answer = new Node('DIV', { 'data-markdown-text-style': 'assistant-message' }, 'Second exact fixture response');
          const controls = new Node('DIV'); controls.append(new Node('BUTTON', { 'aria-label': 'Copy' })); article.append(answer, controls);
          f.body.querySelector('main').append(article);
          const second = await f.run('inspect', { expectedModelChoice: choice(label), expectedUserCounts: [1, 2],
            allowAcknowledgedUserAppend: true });
          expect(second.modelEvidence.selected).toEqual(choice(label)); expect(second.answerComplete).toBe(true);
          expect(second.text).toBe('Second exact fixture response'); expect(picker.secondary.clicks).toBe(secondaryClicks);
          expect(picker.menu.isConnected).toBe(false); expect(picker.primary.text).toBe(label);
          expect(arrows(picker)).toHaveLength(0); expect(picker.slider.events).toHaveLength(0);
        }
      });
      test('fresh selection steps power before selecting the highest plain family once', async () => {
        const { f, picker } = setup(false, { parentReturnAfterSelection: true }); picker.selected('GPT-5.6 Sol');
        const result = await f.run('selectModel', { modelChoice: choice(target) });
        expect(result.selected).toBe(true); expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
        expect(picker.familyOptions.map((node: any) => node.clicks)).toEqual([1, 0, 0]); expect(arrows(picker)).toHaveLength(1);
        expect(picker.menu.values.hidden).toBe(''); expect(f.composer.textContent).toBe('');
      });
      test('mid-turn lower family drift never gains a repair click despite the same Medium intent', async () => {
        const { f, picker } = setup(true); await f.run('inspect', { expectedModelChoice: choice(initial) });
        picker.selected('GPT-5.5');
        const result = await f.run('inspect', { expectedModelChoice: choice(initial) });
        expect(result.error).toBe('model_mismatch'); expect(result.text).toBeUndefined();
        expect(picker.familyOptions.every((node: any) => node.clicks === 0)).toBe(true); expect(arrows(picker)).toHaveLength(0);
      });
      test('a newly offered higher family invalidates current policy proof without automatic mid-turn selection', async () => {
        const { f, picker } = setup(true); await f.run('inspect', { expectedModelChoice: choice(initial) });
        const higher = new Node('DIV', { role: 'menuitemradio', 'aria-checked': 'false' }, 'GPT-6.1'); picker.familyOptions.push(higher);
        const result = await f.run('inspect', { expectedModelChoice: choice(initial) });
        expect(result.error).toBe('model_mismatch'); expect(result.text).toBeUndefined(); expect(higher.clicks).toBe(0);
      });
      test('focus-only prepare rejects power drift before insertion or Send', async () => {
        const { f, picker } = setup(); f.composer.focus = () => { f.document.activeElement = f.composer; picker.selected(target); };
        expect(await f.run('prepare', { expectedModelChoice: choice(initial) })).toMatchObject({ error: 'model_mismatch' }); noSelection(f, picker);
      });
      test('prepare makes a bounded family-power proof with no selection mutation', async () => {
        const { f, picker } = setup(false, { genericHeader: true, unmountMenus: true });
        const result = await f.run('prepare', { expectedModelChoice: choice(initial) });
        expect(result).toMatchObject({ prepared: true, modelEvidence: { selected: choice(initial), source: selectionSource } });
        expect(picker.trigger.clicks).toBe(1); expect(picker.secondary.clicks).toBe(1); expect(picker.menu.isConnected).toBe(false); noSelection(f, picker);
      });
      test('no concrete preset produces no implicit model-selection evidence', async () => {
        const { f, picker } = setup(); const result = await f.run('verifyModel');
        expect(result.modelEvidence).toBeFalsy(); expect(picker.trigger.clicks).toBe(0); noSelection(f, picker);
      });
      test('malformed physical power controls fail without keyboard mutation', async () => {
        for (const change of [
          (p: any) => { p.slider.tagName = 'DIV'; }, (p: any) => { p.slider.values['aria-valuemin'] = '1'; },
          (p: any) => { p.slider.values['aria-valuemax'] = '5'; }, (p: any) => { p.slider.values['aria-valuenow'] = '1.0'; },
          (p: any) => { p.slider.values['aria-orientation'] = 'vertical'; },
          (p: any) => { p.powerItem.append(new Node('SPAN', { ...p.slider.values })); },
        ]) {
          const { f, picker } = setup(); picker.showPower(); change(picker);
          expect((await expire(f, f.run('selectModel', { modelChoice: choice(target) }))).error).toBe('model_unverified'); noSelection(f, picker);
        }
      });
      test('closed-start recognized disabled power is unavailable for fresh actions and unverified for reads', async () => {
        for (const action of ['selectModel', 'discoverModels', 'verifyModel']) for (const disable of [
          (p: any) => { p.slider.disabled = true; },
          (p: any) => { p.slider.values['aria-disabled'] = 'true'; },
          (p: any) => { p.powerItem.values['aria-disabled'] = 'true'; },
          (p: any) => {
            const wrapper = new Node('DIV', { 'aria-disabled': 'true', 'aria-hidden': 'true' });
            p.powerItem.children = []; wrapper.append(p.slider); p.powerItem.append(wrapper);
          },
        ]) {
          const { f, picker } = setup(); disable(picker);
          const result = await f.run(action, action === 'selectModel' ? { modelChoice: choice(target) }
            : action === 'verifyModel' ? { expectedModelChoice: choice(initial) } : {});
          expect(result.error).toBe(action === 'verifyModel' ? 'model_unverified' : 'model_unavailable');
          expect(result.modelEvidence).toBeUndefined(); expect(result.modelChoices).toBeUndefined();
          expect(picker.trigger.clicks).toBe(1); noSelection(f, picker);
        }
      });
      test('duplicate, malformed and unproved family rows cannot establish Latest', async () => {
        for (const change of [
          (p: any) => { p.familyOptions.push(new Node('DIV', { role: 'menuitemradio', 'aria-checked': 'false' }, 'GPT-6')); },
          (p: any) => { p.familyOptions.push(new Node('DIV', { role: 'menuitemradio', 'aria-checked': 'false' }, 'GPT-6.0')); },
          (p: any) => { p.familyOptions[0].values['aria-checked'] = 'mixed'; },
          (p: any) => { p.familyOptions[0].children[0].text = 'GPT-6\nPRIVATE NOTICE'; },
        ]) {
          const { f, picker } = setup(); change(picker);
          expect((await f.run('discoverModels')).error).toBe('model_unverified'); noSelection(f, picker);
        }
      });
      test('an unrelated physical menu never grants picker authority or receives Escape', async () => {
        const { f, picker } = setup(); const foreign = new Node('DIV', { role: 'menu', id: 'foreign' }); f.body.append(foreign);
        expect((await f.run('selectModel', { modelChoice: choice(target) })).error).toBe('model_unverified');
        expect(picker.trigger.clicks).toBe(0); expect(foreign.events).toHaveLength(0); noSelection(f, picker);
      });
      test('a checked family must come from the exact associated popup, not a matching header', async () => {
        const { f, picker } = setup(); picker.primary.values['data-model-id'] = 'GPT-999';
        expect((await f.run('selectModel', { modelChoice: choice(initial) })).modelEvidence.chatSelection.family.key).toBe('GPT-6');
        picker.showFamily(); delete picker.trigger.values['aria-controls'];
        expect((await f.run('verifyModel', { expectedModelChoice: choice(initial) })).error).toBe('model_unverified'); noSelection(f, picker);
      });
      test('same-popup family panel and power view stay associated across portal unmounts', async () => {
        const { f, picker } = setup(false, { genericHeader: true, unmountMenus: true });
        expect(picker.secondary.values['aria-haspopup']).toBeUndefined();
        for (let read = 0; read < 3; read++) {
          expect((await f.run('verifyModel', { expectedModelChoice: choice(initial) })).modelEvidence.selected).toEqual(choice(initial));
          expect(picker.menu.isConnected).toBe(false);
        }
        expect(picker.trigger.clicks).toBe(3); expect(picker.secondary.clicks).toBe(1); noSelection(f, picker);
      });
      test('one-proof preparation and verification reject owner, route, frame, count and mode drift after the final await', async () => {
        for (const action of ['prepare', 'verifyModel']) for (const owned of [false, true])
          for (const drift of ['owner', 'url', 'origin', 'top_frame', 'user_count', 'temporary_mode']) {
            const { f, picker } = setup(owned); if (owned) await f.run('inspect', { expectedModelChoice: choice(initial) });
            closed(picker, () => {
              if (drift === 'owner') f.world.__computaModelOwner = 'foreign-owner';
              if (drift === 'url') f.document.URL += '&foreign-route=true';
              if (drift === 'origin') f.location.origin = 'https://foreign.invalid';
              if (drift === 'top_frame') f.window.top = {};
              if (drift === 'user_count') f.appendUser('Foreign unacknowledged user');
              if (drift === 'temporary_mode') f.temporary.connected = false;
            });
            const result = await f.run(action, { expectedModelChoice: choice(initial) });
            expect(result.error).toBeDefined(); expect(result.error).not.toBe('acknowledged_user_append');
            expect(result.prepared).toBeUndefined(); expect(result.submitted).toBeUndefined(); expect(result.text).toBeUndefined();
            expect(arrows(picker)).toHaveLength(0); expect(f.composer.textContent).toBe('');
          }
      });
      test('fresh selection rejects newly introduced owner, message, association or trigger drift before power input', async () => {
        for (const [caseIndex, change] of [
          (f: any) => { f.world.__computaModelOwner = 'foreign-owner'; }, (f: any) => { f.document.URL += '&foreign=1'; },
          (f: any) => { f.appendUser('Unclaimed user'); }, (f: any) => { const reply = new Node('ARTICLE', { 'data-turn': 'assistant' }); reply.append(new Node('DIV', { 'data-markdown-text-style': 'assistant-message' }, 'Unclaimed answer')); f.body.querySelector('main').append(reply); },
          (f: any) => { f.world.__computaModelFirstSubmitted = true; }, (f: any) => { f.world.__computaModelFirstProof = {}; },
          (f: any, p: any) => { p.trigger.connected = false; }, (f: any, p: any) => { p.trigger.disabled = true; },
          (f: any, p: any) => { delete p.trigger.values['aria-controls']; },
          (f: any) => { f.body.append(new Node('DIV', { role: 'menu', id: 'foreign' })); },
        ].entries()) {
          const { f, picker } = setup(); const show = picker.trigger.onClick;
          picker.trigger.onClick = () => { show(); change(f, picker); };
          const result = await expire(f, f.run('selectModel', { modelChoice: choice(target) }));
          expect(result.error).toBeDefined(); expect(result.selected).toBeUndefined(); expect({ caseIndex, inputs: arrows(picker).length }).toEqual({ caseIndex, inputs: 0 });
          expect(f.composer.textContent).toBe('');
        }
      });
      test('deferred final popup closure is acknowledged before publishing selection', async () => {
        const { f, picker } = setup(false, { unmountMenus: true }); const dismiss = picker.menu.onDispatch; let deferred = false, released = false;
        picker.menu.onDispatch = (event: any) => { if (!deferred) { deferred = true; return; } dismiss(event); };
        const pending = f.run('selectModel', { modelChoice: choice(target) }); await microtasks();
        expect(picker.trigger.clicks).toBe(1); expect(arrows(picker)).toHaveLength(1);
        picker.close(); released = true;
        for (const observer of f.observers) observer.callback([{ type: 'attributes', target: picker.menu, attributeName: 'hidden' }]);
        expect((await pending).selected).toBe(true); expect(released).toBe(true); expect(arrows(picker)).toHaveLength(1);
      });
      test('every closed-popup proof requires a visible enabled trigger with acknowledged closed state', async () => {
        for (const action of ['verifyModel', 'selectModel']) for (const drift of ['hidden', 'disabled', 'open_state']) {
          const { f, picker } = setup(); const dismiss = picker.menu.onDispatch;
          const targetClose = 1;
          let closes = 0, reached!: () => void;
          const changed = new Promise<void>(resolve => { reached = resolve; });
          picker.menu.onDispatch = (event: any) => {
            dismiss(event); if (event.key !== 'Escape' || ++closes !== targetClose) return;
            if (drift === 'hidden') picker.trigger.values.hidden = '';
            else if (drift === 'disabled') picker.trigger.disabled = true;
            else picker.trigger.values['data-state'] = 'open';
            reached();
          };
          const pending = f.run(action, action === 'selectModel' ? { modelChoice: choice(target) }
            : { expectedModelChoice: choice(initial) });
          await changed;
          const opens = picker.trigger.clicks, powers = arrows(picker).length;
          const result = await expire(f, pending);
          expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined(); expect(result.selected).toBeUndefined();
          expect(picker.trigger.clicks).toBe(opens); expect(arrows(picker)).toHaveLength(powers);
          expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(targetClose);
          expect(f.composer.textContent).toBe(''); expect(f.world.__computaModelFirstSubmitted).toBeUndefined();
        }
      });
      test('delayed full trigger closure acknowledgment wakes the same proof without another Escape', async () => {
        for (const action of ['verifyModel', 'selectModel']) {
          const { f, picker } = setup(); const dismiss = picker.menu.onDispatch;
          const targetClose = 1;
          let closes = 0, reached!: () => void, finished = false;
          const changed = new Promise<void>(resolve => { reached = resolve; });
          picker.menu.onDispatch = (event: any) => {
            dismiss(event); if (event.key !== 'Escape' || ++closes !== targetClose) return;
            picker.trigger.values.hidden = ''; picker.trigger.disabled = true; picker.trigger.values['data-state'] = 'open'; reached();
          };
          const pending = f.run(action, action === 'selectModel' ? { modelChoice: choice(target) }
            : { expectedModelChoice: choice(initial) }).then((result: any) => { finished = true; return result; });
          await changed; await microtasks();
          const opens = picker.trigger.clicks;
          expect(finished).toBe(false); expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(targetClose);
          expect(picker.trigger.clicks).toBe(opens);
          delete picker.trigger.values.hidden; picker.trigger.disabled = false; picker.trigger.values['data-state'] = 'closed';
          const changes = [{ type: 'attributes', target: picker.trigger, attributeName: 'hidden' },
            { type: 'attributes', target: picker.trigger, attributeName: 'disabled' },
            { type: 'attributes', target: picker.trigger, attributeName: 'data-state', oldValue: 'open' }];
          for (const observer of f.observers) observer.callback(changes.filter(record =>
            !observer.options?.attributeFilter || observer.options.attributeFilter.includes(record.attributeName)));
          const result = await pending;
          expect(result.modelEvidence.selected).toEqual(choice(action === 'selectModel' ? target : initial));
          expect(picker.trigger.clicks).toBe(1);
          expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
          expect(arrows(picker)).toHaveLength(action === 'selectModel' ? 1 : 0);
          expect(f.composer.textContent).toBe(''); expect(f.world.__computaModelFirstSubmitted).toBeUndefined();
        }
      });
      test('a clicked family returning to Power requires its claimed close and restored trigger and temporary mode', async () => {
        for (const retained of ['none', 'disabled_trigger', 'hidden_temporary']) {
          const { f, picker } = setup(false, { parentReturnAfterSelection: true }); picker.selected('GPT-5.6 Sol');
          const family = picker.familyOptions[0], click = family.onClick, dismiss = picker.menu.onDispatch;
          let parentActive = false, parentEscapes = 0;
          family.onClick = () => {
            click(); parentActive = true; picker.trigger.disabled = true; f.temporary.values['aria-hidden'] = 'true';
          };
          picker.menu.onDispatch = (event: any) => {
            if (event.key === 'Escape' && parentActive) {
              expect(f.world.__computaModelSelection.selectionCloseAttempted).toBe(true);
              expect(picker.menu.contains(picker.powerItem)).toBe(true); parentEscapes++; parentActive = false;
              dismiss(event);
              if (retained !== 'disabled_trigger') picker.trigger.disabled = false;
              if (retained !== 'hidden_temporary') delete f.temporary.values['aria-hidden'];
            } else dismiss(event);
          };
          const pending = f.run('selectModel', { modelChoice: choice(initial) });
          const result = retained === 'disabled_trigger' ? await expire(f, pending) : await pending;
          expect(parentEscapes).toBe(1); expect(family.clicks).toBe(1); expect(arrows(picker)).toHaveLength(0);
          if (retained === 'none') {
            expect(result.selected).toBe(true); expect(f.world.__computaModelSelection.familyCloseAcknowledged).toBe(true);
            expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
          } else {
            expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
            expect(f.world.__computaModelSelection.familyCloseAcknowledged).not.toBe(true);
            expect(picker.trigger.clicks).toBe(1);
          }
          expect(f.composer.textContent).toBe(''); expect(f.world.__computaModelFirstSubmitted).toBeUndefined();
        }
      });
      test('a consumed post-family opening permits one bounded claimed recovery with no selection or Send replay', async () => {
        for (const ignoreRecovery of [false, true]) {
          const { f, picker } = setup(false, { parentReturnAfterSelection: true }); picker.selected('GPT-5.6 Sol');
          const operationID = 'b7ea6b9c-81c8-45ef-8bdb-1f2c52c103de';
          const clocks: { request: any; expire: () => void }[] = [];
          let firstClock!: () => void, secondClock!: () => void;
          const waitingFirst = new Promise<void>(resolve => { firstClock = resolve; });
          const waitingSecond = new Promise<void>(resolve => { secondClock = resolve; });
          f.window.webkit.messageHandlers.computaModelClock = { postMessage: (request: any) => new Promise<void>(resolve => {
            clocks.push({ request, expire: resolve }); if (clocks.length === 1) firstClock(); else secondClock();
          }) };
          const open = picker.trigger.onClick;
          picker.trigger.onClick = () => {
            if (picker.trigger.clicks === 2 || ignoreRecovery && picker.trigger.clicks === 3) return;
            open();
          };
          const pending = f.run('selectModel', { modelChoice: choice(initial), operationID });
          await waitingFirst;
          expect(picker.trigger.clicks).toBe(2); expect(clocks[0].request.operationID).toBe(operationID);
          expect(clocks[0].request.milliseconds).toBeGreaterThan(0); expect(clocks[0].request.milliseconds).toBeLessThanOrEqual(900);
          expect(f.world.__computaModelSelection.familyCloseAcknowledged).toBe(true);
          f.advanceTime(901); clocks[0].expire();
          if (ignoreRecovery) {
            await waitingSecond;
            expect(picker.trigger.clicks).toBe(3); expect(clocks[1].request.milliseconds).toBeLessThanOrEqual(900);
            f.advanceTime(901); clocks[1].expire();
          }
          const result = await pending;
          expect(f.world.__computaModelSelection.openingRecoveryAttempted).toBe(true);
          expect(picker.familyOptions.map((node: any) => node.clicks)).toEqual([1, 0, 0]);
          expect(arrows(picker)).toHaveLength(0); expect(f.composer.textContent).toBe('');
          expect(f.world.__computaModelFirstSubmitted).toBeUndefined();
          if (ignoreRecovery) {
            expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined();
            expect((await f.run('selectModel', { modelChoice: choice(initial) })).error).toBe('model_unverified');
            expect(picker.trigger.clicks).toBe(3);
          } else {
            expect(result.selected).toBe(true); expect(result.modelEvidence.chatSelection.family.key).toBe('GPT-6');
            expect(picker.trigger.clicks).toBe(3);
          }
        }
      });
      test('a timed-out read cannot dismiss or mutate the popup claimed by its replacement', async () => {
        const { f, picker } = setup(); await f.run('inspect');
        const oldOperation = '7aac12d2-bcb5-486c-b5f3-244ae6d733b6';
        const replacementOperation = 'c160a144-3480-4768-883d-f5d459480451';
        let expireOld!: () => void, oldWaitStarted!: () => void, replacementWaitStarted!: () => void;
        const oldWaiting = new Promise<void>(resolve => { oldWaitStarted = resolve; });
        const replacementWaiting = new Promise<void>(resolve => { replacementWaitStarted = resolve; });
        f.window.webkit.messageHandlers.computaModelClock = { postMessage: (request: any) => new Promise<void>(resolve => {
          if (request.operationID === oldOperation) { expireOld = resolve; oldWaitStarted(); }
          else if (request.operationID === replacementOperation) replacementWaitStarted();
          else throw new Error('Unexpected fixture clock operation');
        }) };
        const open = picker.trigger.onClick, dismiss = picker.menu.onDispatch;
        picker.trigger.onClick = () => {}; // The first opening exists, but its DOM acknowledgement is delayed.
        const oldRead = f.run('verifyModel', { expectedModelChoice: choice(initial), operationID: oldOperation });
        await oldWaiting;
        expect(picker.trigger.clicks).toBe(1);
        picker.trigger.onClick = open; picker.showPower();
        let heldReplacementClose = false;
        picker.menu.onDispatch = (event: any) => {
          if (event.key === 'Escape' && !heldReplacementClose) { heldReplacementClose = true; return; }
          dismiss(event);
        };
        const replacementRead = f.run('verifyModel', { expectedModelChoice: choice(initial), operationID: replacementOperation });
        await replacementWaiting;
        expect(heldReplacementClose).toBe(true);
        const effects = () => ({ opens: picker.trigger.clicks, panels: picker.secondary.clicks,
          dismissals: picker.menu.events.filter((event: any) => event.key === 'Escape').length, powers: arrows(picker).length });
        const before = effects(); expect(before.dismissals).toBe(1);
        expireOld();
        const stale = await oldRead;
        expect(stale.error).toBe('document_changed'); expect(stale.modelEvidence).toBeUndefined();
        expect(effects()).toEqual(before);
        expect(picker.menu.values.hidden).toBeUndefined();
        // Acknowledge only the replacement's already-dispatched Escape.
        picker.close();
        for (const observer of f.observers) observer.callback([{ type: 'attributes', target: picker.menu, attributeName: 'hidden' }]);
        const replacement = await replacementRead;
        expect(replacement).toMatchObject({ modelEvidence: { selected: choice(initial), source: selectionSource,
          chatSelection: { family: { key: 'GPT-6', label: 'GPT-6' }, power: { key: 'medium', label: 'Medium' } } } });
        expect(effects()).toEqual({ opens: 2, panels: 1, dismissals: 2, powers: 0 });
        expect(picker.menu.values.hidden).toBe(''); noSelection(f, picker);
      });
      test('ignored Escape is claimed once and its deadline cannot reopen or select', async () => {
        const { f, picker } = setup(); picker.menu.onDispatch = () => {};
        const result = await expire(f, f.run('selectModel', { modelChoice: choice(initial) }));
        expect(result.error).toBe('model_unverified'); expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1);
        for (let retry = 0; retry < 3; retry++) expect((await f.run('selectModel', { modelChoice: choice(initial) })).error).toBe('model_unverified');
        expect(picker.trigger.clicks).toBe(1); noSelection(f, picker);
      });
      test('lost Escape acknowledgment cannot dispatch another dismissal in finally or a later selection call', async () => {
        const { f, picker } = setup(); const dismiss = picker.menu.onDispatch;
        picker.menu.onDispatch = (event: any) => { dismiss(event); throw new Error('PRIVATE lost Escape'); };
        expect((await f.run('selectModel', { modelChoice: choice(initial) })).error).toBe('model_unverified');
        expect((await f.run('selectModel', { modelChoice: choice(initial) })).error).toBe('model_unverified');
        expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1); noSelection(f, picker);
      });
      test('lost primary opening acknowledgment cannot replay its click', async () => {
        const { f, picker } = setup(); picker.trigger.onClick = () => { throw new Error('PRIVATE lost opening'); };
        expect((await f.run('selectModel', { modelChoice: choice(target) })).error).toBe('model_unverified');
        for (let retry = 0; retry < 3; retry++) expect((await f.run('selectModel', { modelChoice: choice(target) })).error).toBe('model_unverified');
        expect(picker.trigger.clicks).toBe(1); noSelection(f, picker);
      });
      test('lost power-step acknowledgment never repeats an input already dispatched', async () => {
        const { f, picker } = setup(); const step = picker.powerItem.onDispatch;
        picker.powerItem.onDispatch = (event: any) => { step(event); throw new Error('PRIVATE lost power'); };
        expect((await f.run('selectModel', { modelChoice: choice(target) })).error).toBe('model_unverified');
        for (let retry = 0; retry < 3; retry++) expect((await f.run('selectModel', { modelChoice: choice(target) })).error).toBe('model_unverified');
        expect(arrows(picker)).toHaveLength(1); expect(picker.slider.values['aria-valuenow']).toBe('2'); expect(f.composer.textContent).toBe('');
      });
      test('lost family-change acknowledgment never repeats the clicked newest row', async () => {
        const { f, picker } = setup(); picker.selected('GPT-5.6 Sol'); const node = picker.familyOptions[0], click = node.onClick;
        node.onClick = () => { click(); throw new Error('PRIVATE lost family'); };
        expect((await f.run('selectModel', { modelChoice: choice(initial) })).error).toBe('model_unverified');
        expect((await f.run('selectModel', { modelChoice: choice(initial) })).error).toBe('model_unverified');
        expect(node.clicks).toBe(1); expect(arrows(picker)).toHaveLength(0);
      });
      test('an ignored power step expires once without retry or accepting the old value', async () => {
        const { f, picker } = setup(); picker.powerItem.onDispatch = () => {};
        expect((await expire(f, f.run('selectModel', { modelChoice: choice(target) }))).error).toBe('model_unverified');
        expect((await f.run('selectModel', { modelChoice: choice(target) })).error).toBe('model_unverified'); expect(arrows(picker)).toHaveLength(1);
      });
      test('an ignored newest-family click expires once without input replay', async () => {
        const { f, picker } = setup(); picker.selected('GPT-5.6 Sol'); const node = picker.familyOptions[0]; node.onClick = () => {};
        expect((await expire(f, f.run('selectModel', { modelChoice: choice(initial) }))).error).toBe('model_unverified');
        expect((await f.run('selectModel', { modelChoice: choice(initial) })).error).toBe('model_unverified'); expect(node.clicks).toBe(1); expect(arrows(picker)).toHaveLength(0);
      });
      test('a delayed sequential power acknowledgment wakes through a DOM event without another input', async () => {
        const { f, picker } = setup(); const step = picker.powerItem.onDispatch; let event: any;
        picker.powerItem.onDispatch = (value: any) => { event = value; };
        const pending = f.run('selectModel', { modelChoice: choice(target) }); await microtasks();
        expect(event.key).toBe('ArrowRight'); expect(arrows(picker)).toHaveLength(1); step(event);
        for (const observer of f.observers) observer.callback([{ type: 'attributes', target: picker.slider, attributeName: 'aria-valuenow' }]);
        expect((await pending).selected).toBe(true); expect(arrows(picker)).toHaveLength(1);
      });
      test('a skipped power acknowledgment cannot be accepted as an observed sequential step', async () => {
        const { f, picker } = setup(); picker.powerItem.onDispatch = () => picker.selected('Pro');
        expect((await f.run('selectModel', { modelChoice: choice(target) })).error).toBe('model_unverified'); expect(arrows(picker)).toHaveLength(1);
      });
      test('completed selection cannot silently repair subsequent family or power drift', async () => {
        for (const drift of ['Medium', 'GPT-5.5']) {
          const { f, picker } = setup(); expect((await f.run('selectModel', { modelChoice: choice(target) })).selected).toBe(true);
          picker.selected(drift); const count = arrows(picker).length;
          expect((await f.run('selectModel', { modelChoice: choice(target) })).error).toBe('model_mismatch'); expect(arrows(picker)).toHaveLength(count);
          expect(picker.familyOptions.every((node: any) => node.clicks === 0)).toBe(true);
        }
      });
      test('physical trigger replacement or lost association after close cannot admit or reopen proof', async () => {
        for (const change of [
          (f: any, p: any) => { p.trigger.connected = false; f.body.append(new Node('BUTTON', { ...p.trigger.values })); },
          (f: any, p: any) => { p.trigger.disabled = true; },
          (f: any) => { f.body.append(new Node('DIV', { role: 'menu', id: 'foreign' })); },
        ]) {
          const { f, picker } = setup(); const dismiss = picker.menu.onDispatch;
          picker.menu.onDispatch = (event: any) => { dismiss(event); change(f, picker); };
          const result = await expire(f, f.run('verifyModel', { expectedModelChoice: choice(initial) }));
          expect(result.error).toBe('model_unverified'); expect(result.modelEvidence).toBeUndefined(); noSelection(f, picker);
        }
        // Association is mandatory while the physical popup is visible.
        const visible = setup(), showFamily = visible.picker.secondary.onClick;
        visible.picker.secondary.onClick = () => { showFamily(); delete visible.picker.trigger.values['aria-controls']; };
        const rejected = await expire(visible.f, visible.f.run('verifyModel', { expectedModelChoice: choice(initial) }));
        expect(rejected.error).toBe('model_unverified'); expect(rejected.modelEvidence).toBeUndefined(); noSelection(visible.f, visible.picker);

        // Actual closed chrome clears its IDREF after physically removing the popup.
        const closed = setup(), dismiss = closed.picker.menu.onDispatch;
        closed.picker.menu.onDispatch = (event: any) => { dismiss(event); delete closed.picker.trigger.values['aria-controls']; };
        const accepted = await closed.f.run('verifyModel', { expectedModelChoice: choice(initial) });
        expect(accepted.modelEvidence.selected).toEqual(choice(initial));
        expect(closed.picker.menu.isConnected).toBe(false); expect(closed.picker.trigger.clicks).toBe(1); noSelection(closed.f, closed.picker);
      });
      test('temporary mode hidden only by the owned popup must return before final admission', async () => {
        for (const drift of [false, true]) {
          const { f, picker } = setup(); const open = picker.trigger.onClick, dismiss = picker.menu.onDispatch;
          picker.trigger.onClick = () => { open(); f.temporary.values['aria-hidden'] = 'true'; };
          picker.menu.onDispatch = (event: any) => { dismiss(event); delete f.temporary.values['aria-hidden']; if (drift) f.temporary.connected = false; };
          const result = await f.run('verifyModel', { expectedModelChoice: choice(initial) });
          if (drift) expect(result.error).toBe('temporary_mode_unverified'); else expect(result.modelEvidence.selected).toEqual(choice(initial));
          noSelection(f, picker);
        }
      });
      test('a transient checked-power flip and restoration during a read still rejects', async () => {
        const { f, picker } = setup(); const dismiss = picker.menu.onDispatch; let flipped = false;
        picker.menu.onDispatch = (event: any) => {
          dismiss(event); if (flipped) return; flipped = true;
          picker.selected(target); picker.selected(initial);
          for (const observer of f.observers) observer.callback([{ type: 'attributes', target: picker.slider, attributeName: 'aria-valuenow', oldValue: '2' }]);
        };
        expect((await f.run('verifyModel', { expectedModelChoice: choice(initial) })).error).toBe('model_mismatch'); noSelection(f, picker);
      });
      for (const field of ['power', 'family']) test(`a previously observed ${field} switch and restoration permanently invalidates the owned inference pin`, async () => {
        const { f, picker } = setup();
        expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
        const pin = f.world.__computaChatPresetPin;
        expect(pin.controls instanceof WeakMap).toBe(true);
        if (field === 'power') {
          picker.selected(target); picker.selected(initial);
          f.observers[0].callback([{ type: 'attributes', target: picker.slider, attributeName: 'aria-valuenow', oldValue: '2' }]);
        } else {
          picker.selected('GPT-5.5'); picker.selected('GPT-6');
          f.observers[0].callback([{ type: 'attributes', target: picker.familyOptions[0], attributeName: 'aria-checked', oldValue: 'false' },
            { type: 'attributes', target: picker.familyOptions[2], attributeName: 'aria-checked', oldValue: 'true' }]);
        }
        expect(pin.invalidated).toBe(true); const before = picker.trigger.clicks;
        for (const action of ['verifyModel', 'prepare', 'sendReady', 'submit']) {
          const result = await f.run(action, { expectedModelChoice: choice(initial), prompt: 'PRIVATE NEVER SENT' });
          expect(result.error).toBe('model_mismatch'); expect(result.modelEvidence).toBeUndefined(); expect(result.submitted).toBeUndefined();
        }
        expect(picker.trigger.clicks).toBe(before); noSelection(f, picker);
      });
      test('same-value tracked attributes and popup mount visibility never invalidate the observed pin', async () => {
        const { f, picker } = setup(false, { unmountMenus: true });
        expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
        const pin = f.world.__computaChatPresetPin; picker.showPower();
        f.observers[0].callback([{ type: 'attributes', target: picker.slider, attributeName: 'aria-valuenow', oldValue: '1' },
          { type: 'attributes', target: picker.familyOptions[0], attributeName: 'aria-checked', oldValue: 'true' },
          { type: 'attributes', target: picker.menu, attributeName: 'hidden', oldValue: '' },
          { type: 'childList', target: f.body, addedNodes: [picker.menu], removedNodes: [] }]);
        expect(pin.invalidated).toBeUndefined(); picker.close();
        expect((await f.run('verifyModel', { expectedModelChoice: choice(initial) })).modelEvidence.selected).toEqual(choice(initial)); noSelection(f, picker);
      });
      test('foreign and conversation-authored controls cannot invalidate a previously observed selection pin', async () => {
        const { f, picker } = setup(); expect((await f.run('selectModel', { modelChoice: choice(initial) })).selected).toBe(true);
        const pin = f.world.__computaChatPresetPin;
        const foreign = new Node('SPAN', { role: 'slider', 'aria-valuenow': '4' });
        const authored = new Node('DIV', { role: 'menuitemradio', 'aria-checked': 'true' }, 'GPT-999');
        f.answer.append(authored);
        f.observers[0].callback([{ type: 'attributes', target: foreign, attributeName: 'aria-valuenow', oldValue: '1' },
          { type: 'attributes', target: authored, attributeName: 'aria-checked', oldValue: 'false' }]);
        expect(pin.invalidated).toBeUndefined();
        expect((await f.run('verifyModel', { expectedModelChoice: choice(initial) })).modelEvidence.selected).toEqual(choice(initial)); noSelection(f, picker);
      });
      test('generic and established reads never gain opening replay after an unacknowledged click', async () => {
        for (const owned of [false, true]) {
          const { f, picker } = setup(owned); if (owned) await f.run('inspect', { expectedModelChoice: choice(initial) });
          const before = picker.trigger.clicks;
          let markOpened!: () => void; const opened = new Promise<void>(resolve => { markOpened = resolve; });
          picker.trigger.onClick = () => markOpened();
          const pending = f.run('verifyModel', { expectedModelChoice: choice(initial) });
          await opened; // Expire only after digest work reaches this exact owned opening.
          expect((await expire(f, pending)).error).toBe('model_unverified');
          expect(picker.trigger.clicks - before).toBe(1); expect(arrows(picker)).toHaveLength(0);
        }
      });
      test('failed discovery closure retains its one claimed dismissal across repeated discovery calls', async () => {
        const { f, picker } = setup(); picker.menu.onDispatch = () => {};
        const result = await expire(f, f.run('discoverModels')); expect(result.error).toBe('model_unverified');
        expect((await f.run('discoverModels')).error).toBe('model_unverified');
        expect(picker.menu.events.filter((event: any) => event.key === 'Escape')).toHaveLength(1); expect(picker.trigger.clicks).toBe(1); noSelection(f, picker);
      });
    }

    test('a generic header cannot reuse selection evidence when its menu association changed', async () => {
      const { f, picker } = setup(false, { genericHeader: true, unmountMenus: true });
      await advance(f, 'selectModel', { modelChoice: choice(target) });
      delete picker.trigger.values['aria-controls']; delete picker.menu.values['aria-labelledby']; picker.open();
      expect(await f.run('verifyModel', { expectedModelChoice: choice(target) })).toMatchObject({ error: 'model_unverified' });
      expect(picker.options.find((option: any) => option.children[0].text === target).clicks).toBe(1);
    });

    test('generic-header verification catches drift during digest and does not admit a response', async () => {
      const { f, picker } = setup(true, { genericHeader: true, unmountMenus: true });
      f.onDigest(() => picker.selected(target));
      const result = await f.run('inspect', { expectedModelChoice: choice(initial) });
      expect(result).toMatchObject({ error: 'model_mismatch' }); expect(result.text).toBeUndefined();
      expect(picker.options.every((option: any) => option.clicks === 0)).toBe(true);
    });

    test('fresh picker reads do not generate a transport wake loop but real model and response changes wake', async () => {
      const { f, picker } = setup(false, { genericHeader: true, unmountMenus: true });
      await f.run('verifyModel', { expectedModelChoice: choice(initial) });
      const observer = f.observers[0];
      observer.callback([{ type: 'childList', target: f.body, addedNodes: [picker.menu], removedNodes: [] },
        { type: 'attributes', target: picker.trigger, attributeName: 'aria-expanded' }]);
      f.flush(); expect(f.posted.length).toBe(0);
      if (provider === 'chatgpt') expect(observer.options.attributeFilter).toContain('aria-valuenow');
      observer.callback([{ type: 'attributes', target: provider === 'chatgpt' ? picker.slider : picker.options[0],
        attributeName: provider === 'chatgpt' ? 'aria-valuenow' : 'aria-checked' }]);
      f.flush(); expect(f.posted.length).toBe(1);
      observer.callback([{ type: 'childList', target: f.answer, addedNodes: [new Node('SPAN', {}, 'PRIVATE RESPONSE')], removedNodes: [] },
        { type: 'childList', target: f.body, addedNodes: [], removedNodes: [picker.menu] }]);
      f.flush(); expect(f.posted.length).toBe(2);
      expect(JSON.stringify(f.posted)).not.toContain('PRIVATE');
    });

    test('mount-time visibility of an exact controlled portal stays quiet before its root is tracked', async () => {
      const { f, picker } = setup(false, { genericHeader: true, unmountMenus: true });
      const open = picker.trigger.onClick;
      let mountObserved = false;
      picker.trigger.onClick = () => {
        open();
        if (!picker.menu.isConnected || mountObserved) return;
        mountObserved = true;
        const scope = f.world.__computaModelReadUI;
        expect(scope.ids).toContain(picker.menu.getAttribute('id'));
        expect(scope.roots.includes(picker.menu)).toBe(false);
        // A real MutationObserver can deliver the newly appended portal's
        // visibility record before the awaited reader tracks its new root.
        f.observers[0].callback([
          { type: 'childList', target: f.body, addedNodes: [picker.menu], removedNodes: [] },
          { type: 'attributes', target: picker.menu, attributeName: 'style' },
          { type: 'attributes', target: picker.menu.children[0], attributeName: 'aria-hidden' },
        ]);
        f.flush(); expect(f.posted.length).toBe(0);
        f.observers[0].callback([{ type: 'attributes', target: provider === 'chatgpt' ? picker.slider : picker.options[0],
          attributeName: provider === 'chatgpt' ? 'aria-valuenow' : 'aria-checked' }]);
        f.flush(); expect(f.posted.length).toBe(1);
        const unrelated = new Node('DIV', { role: 'menu', id: 'unrelated-popup', hidden: '' }); f.body.append(unrelated);
        f.observers[0].callback([{ type: 'attributes', target: unrelated, attributeName: 'style' }]);
        f.flush(); expect(f.posted.length).toBe(2);
        const wrongRole = new Node('BUTTON', { id: picker.menu.getAttribute('id'), hidden: '' }); f.body.append(wrongRole);
        f.observers[0].callback([{ type: 'attributes', target: wrongRole, attributeName: 'style' }]);
        f.flush(); expect(f.posted.length).toBe(3);
        const messagePortal = new Node('DIV', { role: 'menu', id: picker.menu.getAttribute('id'), hidden: '' });
        messagePortal.append(new Node('SPAN', { 'data-message-author-role': 'assistant' }, 'PRIVATE RESPONSE'));
        f.body.append(messagePortal);
        f.observers[0].callback([{ type: 'attributes', target: messagePortal, attributeName: 'style' }]);
        f.flush(); expect(f.posted.length).toBe(4);
        expect(JSON.stringify(f.posted)).not.toContain('PRIVATE');
        for (const extra of [unrelated, wrongRole, messagePortal]) {
          f.body.children = f.body.children.filter((node: any) => node !== extra);
          extra.parentElement = null; extra.connected = false;
        }
      };
      expect((await f.run('verifyModel', { expectedModelChoice: choice(initial) })).modelEvidence.selected).toEqual(choice(initial));
      expect(mountObserved).toBe(true);
    });

    if (provider === 'gemini') test('real Gemini selection class and marker changes wake while active-only chrome and portal changes do not', async () => {
      const { f, picker } = setup(false, { genericHeader: true, geminiMenuitemMarkers: true });
      await f.run('verifyModel', { expectedModelChoice: choice(initial) });
      expect(f.observers[0].options.attributeOldValue).toBe(true);
      picker.open();
      const observer = f.observers[0], row = picker.options[0];
      row.values.class = 'ng-star-inserted active focused';
      observer.callback([{ type: 'attributes', target: row, attributeName: 'class', oldValue: 'ng-star-inserted' }]);
      f.flush(); expect(f.posted.length).toBe(0);
      row.values.class += ' selected';
      observer.callback([{ type: 'attributes', target: row, attributeName: 'class', oldValue: 'ng-star-inserted active focused' }]);
      f.flush(); expect(f.posted.length).toBe(1);
      const marker = new Node('GEM-ICON', { 'aria-label': 'Selected' }); row.append(marker);
      observer.callback([{ type: 'childList', target: row, addedNodes: [marker], removedNodes: [] }]);
      f.flush(); expect(f.posted.length).toBe(2);
      row.children = row.children.filter((node: any) => node !== marker);
      observer.callback([{ type: 'childList', target: row, addedNodes: [], removedNodes: [marker] }]);
      f.flush(); expect(f.posted.length).toBe(3);
      row.values.class = 'ng-star-inserted active';
      observer.callback([{ type: 'attributes', target: row, attributeName: 'class', oldValue: 'ng-star-inserted active focused selected' }]);
      f.flush(); expect(f.posted.length).toBe(4);
      observer.callback([{ type: 'childList', target: f.body, addedNodes: [picker.menu], removedNodes: [] },
        { type: 'attributes', target: picker.menu, attributeName: 'class', oldValue: 'closed' }]);
      f.flush(); expect(f.posted.length).toBe(4);
      picker.menu.connected = false;
      observer.callback([{ type: 'childList', target: f.body, addedNodes: [], removedNodes: [picker.menu] },
        { type: 'childList', target: row, addedNodes: [marker], removedNodes: [] }]);
      f.flush(); expect(f.posted.length).toBe(4);
    });

    if (provider === 'chatgpt') test('actual ChatGPT Send claims its old count before click and a lost acknowledgment cannot replay', async () => {
      const { f } = setup();
      const prompt = 'Synthetic first submit\n\n' + markerLine;
      f.composer.text = prompt; f.world.__computaModelFirstPrompt = prompt;
      const send = new Node('BUTTON', { 'data-testid': 'send-button' }); f.body.append(send);
      send.onClick = () => { expect(f.world.__computaModelLastSubmissionCount).toBe(0); throw new Error('lost Send acknowledgment'); };
      await expect(f.run('submit', { expectedUserCounts: [0, 1], expectedModelChoice: choice(initial), prompt }))
        .rejects.toThrow('lost Send acknowledgment');
      expect(f.world.__computaModelLastSubmissionCount).toBe(0); expect(send.clicks).toBe(1);
      expect((await f.run('submit', { expectedUserCounts: [0, 1], expectedModelChoice: choice(initial), prompt })).error).toBe('conversation_changed');
      expect(send.clicks).toBe(1);
    });

    test('more than twenty replaced portal IDs keep newest ownership bounded and never suppress unrelated events', async () => {
      const { f, picker } = setup(false, { genericHeader: true, unmountMenus: true });
      let latest: any;
      for (let index = 0; index < 24; index++) {
        if (provider === 'chatgpt') latest = picker.replaceMenu(`fresh-model-menu-${index}`);
        else {
        latest = new Node('DIV', { id: `fresh-model-menu-${index}`, role: 'menu', 'aria-labelledby': 'model-picker-button', hidden: '' });
        latest.connected = false;
        const selected = new Node('DIV', { role: 'menuitemradio', 'aria-checked': 'true' });
        selected.append(new Node('SPAN', {}, initial)); latest.append(selected); f.body.append(latest);
        picker.trigger.values['aria-controls'] = latest.values.id;
        const current = latest;
        picker.trigger.onClick = () => {
          if (current.values.hidden === undefined) { current.values.hidden = ''; current.connected = false; }
          else { delete current.values.hidden; current.connected = true; }
        };
        if (provider === 'chatgpt' || provider === 'claude') current.onDispatch = (event: any) => {
          if (event.key === 'Escape') { current.values.hidden = ''; current.connected = false; }
        };
        }
        const current = latest;
        expect((await f.run('verifyModel', { expectedModelChoice: choice(initial) })).modelEvidence.selected).toEqual(choice(initial));
        const scope = f.world.__computaModelReadUI;
        expect(scope.roots.length).toBeLessThanOrEqual(16); expect(scope.ids.length).toBeLessThanOrEqual(16);
        expect(scope.roots.includes(current)).toBe(true); expect(scope.roots.includes(picker.trigger)).toBe(true);
        expect(scope.ids.includes(current.values.id)).toBe(true);
        const before = f.posted.length;
        f.observers[0].callback([{ type: 'childList', target: f.body, addedNodes: [current], removedNodes: [] }]);
        f.flush(); expect(f.posted.length).toBe(before);
      }
      const before = f.posted.length;
      f.observers[0].callback([{ type: 'childList', target: f.answer, addedNodes: [new Node('SPAN', {}, 'PRIVATE RESPONSE')], removedNodes: [] }]);
      f.flush(); expect(f.posted.length).toBe(before + 1);
      f.observers[0].callback([{ type: 'attributes', target: picker.trigger, attributeName: 'aria-label' }]);
      f.flush(); expect(f.posted.length).toBe(before + 2);
    });

    test('response metadata diagnostics report model attribute names without promoting opaque values or prose', async () => {
      const { f } = setup(true);
      await f.run('inspect');
      const root = provider === 'chatgpt' ? f.answer.parentElement : f.response;
      root.values['data-model-id'] = 'PRIVATE OPAQUE BACKEND ID';
      const responseFamily = provider === 'chatgpt' ? 'GPT-6' : initial;
      root.values['data-model-label'] = responseFamily;
      f.answer.append(new Node('SPAN', {}, 'I am ' + target));
      const result = await f.run('modelDiagnostic');
      expect(result.modelDiagnostic.responseMetadata).toMatchObject({ present: true,
        modelAttributes: [{ name: 'data-model-id', recognizedFamily: null, valueLength: 25 },
          { name: 'data-model-label', recognizedFamily: responseFamily, valueLength: responseFamily.length }] });
      expect(JSON.stringify(result.modelDiagnostic)).not.toContain('PRIVATE');
      expect(result.modelEvidence?.response).toBeUndefined();
      const completed = await f.run('inspect', { expectedModelChoice: choice(initial) });
      expect(completed.modelDiagnostic.responseMetadata.modelAttributes).toEqual(result.modelDiagnostic.responseMetadata.modelAttributes);
      expect(completed.modelEvidence.verification).toBe('website_selection');
    });

    test('cleanup Stop remains usable after selected-model drift', async () => {
      const { f, picker } = setup();
      const stop = f.stop || new Node('BUTTON', { 'aria-label': 'Stop streaming' });
      if (!f.stop) f.body.append(stop); else stop.connected = true;
      expect(await f.run('stop', { expectedModelChoice: choice(target) })).toMatchObject({ stopped: true });
      expect(stop.clicks).toBe(1); expect(picker.trigger.clicks).toBe(0);
    });

    test('discovery and selection cannot mutate nonempty conversations', async () => {
      const { f, picker } = setup(true);
      await f.run('inspect');
      for (const action of ['discoverModels', 'selectModel'])
        expect(await f.run(action, { modelChoice: choice(target) })).toMatchObject({ error: 'not_fresh' });
      expect(picker.trigger.clicks).toBe(0);
    });

    test('bounded diagnostics omit private prompt, reply and account data', async () => {
      const { f, picker } = setup(true);
      await f.run('inspect');
      f.answer.append(new Node('SPAN', {}, 'PRIVATE REPLY SENTINEL'));
      picker.trigger.values['data-account-id'] = 'PRIVATE ACCOUNT SENTINEL';
      const result = await f.run('modelDiagnostic');
      const serialized = JSON.stringify(result.modelDiagnostic);
      expect(serialized).not.toContain('PRIVATE'); expect(serialized).not.toContain('Computa session marker');
      expect(serialized.length).toBeLessThanOrEqual(8192);
      if (provider !== 'claude') expect(result.modelDiagnostic.lastModelTrigger).toBeUndefined();
    });
  });
}
