export function phoneUsage(api) {
  const button = document.getElementById('model-usage');
  const panel = document.getElementById('usage-detail');
  const title = document.getElementById('usage-heading');
  const details = document.getElementById('usage-windows');
  const track = button.querySelector('circle');
  const arc = track.nextElementSibling;
  const format = new Intl.DateTimeFormat(undefined,{month:'short',day:'numeric',hour:'numeric',minute:'2-digit'});
  let route, label, windows = [], updating = false, stamp = 0, revision = 0;
  function draw() {
    const current = windows.filter(w => w.resetsAt == null || w.resetsAt > Date.now());
    const remaining = current.length ? Math.min(...current.map(w => w.remaining)) : undefined;
    if (remaining === undefined) track.setAttribute('stroke-dasharray','2 2');
    else track.removeAttribute('stroke-dasharray');
    arc.setAttribute('stroke-dasharray',remaining > 0 ? remaining + ' 100' : '0 100');
    arc.setAttribute('visibility',remaining > 0 ? 'visible' : 'hidden');
    const summary = remaining === undefined ? (updating ? 'Checking usage…' : 'Usage unavailable') : remaining + '% left';
    button.setAttribute('aria-label',label + ' usage. ' + summary);
    title.textContent = label + ' usage';
    const lines = current.map(w => {
      const line = document.createElement('p'), value = document.createElement('strong');
      value.textContent = w.remaining + '% left';
      line.append(w.label + ' · ',value);
      if (w.resetsAt != null) {
        const reset = document.createElement('small');
        reset.textContent = 'Resets ' + format.format(w.resetsAt);
        line.append(reset);
      }
      return line;
    });
    details.replaceChildren(...(lines.length ? lines : [summary]));
  }
  async function refresh() {
    if (!route || document.hidden || button.closest('section[hidden]')) return;
    draw();
    if (updating || Date.now() - stamp < 30_000) return;
    const request = revision;
    updating = true;
    draw();
    try {
      const result = await api('/usage?' + route);
      if (request === revision) windows = result.windows ?? [];
    } catch {
      if (request === revision) windows = [];
    } finally {
      if (request === revision) {
        stamp = Date.now(); updating = false; draw();
      }
    }
  }
  button.addEventListener('click',refresh);
  return {
    select(chat,profile,model,name) {
      const query = chat != null && profile && model
        ? new URLSearchParams({model,...(chat ? {chat} : {profile})}).toString() : undefined;
      if (query === route && name === label) return;
      revision++;
      panel.hidePopover();
      route = query; label = name; windows = []; updating = false; stamp = 0;
      button.hidden = !query;
      if (query) { draw(); void refresh(); }
    },
    refresh,
  };
}
