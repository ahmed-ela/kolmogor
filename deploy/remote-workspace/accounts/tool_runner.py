"""Dispatch verified workspace actions into a tenant's browser or a single-use shell pod."""
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent
SHELL_RUNNER = (ROOT / 'terminal-command.cjs').read_text()
BROWSER_RUNNER = (ROOT / 'browser-action.cjs').read_text()


def terminal(ns, command, kubectl, run):
    # Shell text is a single data argument inside a disposable, credential-free pod.
    # A job deletes background children with the container and expires after a broker outage.
    if not isinstance(command, str) or not command.strip() or '\0' in command or len(command.encode()) > 4096:
        raise ValueError('Invalid terminal command.')
    query = kubectl(ns,'get','networkpolicy','terminal-isolation','--ignore-not-found','-o','json')
    policy_json = run(query).stdout
    if not policy_json.strip():
        run(kubectl(ns,'apply','-f',str(ROOT.parent / 'k3s/terminal-isolation.yaml')))
        policy_json = run(query).stdout
    policy = json.loads(policy_json)['spec']
    if (policy.get('podSelector') != {'matchLabels': {'app':'workspace-terminal'}}
            or set(policy.get('policyTypes', [])) != {'Ingress','Egress'} or policy.get('ingress') or policy.get('egress')):
        raise ValueError('Workspace terminal isolation is unavailable.')
    pod = {
        'restartPolicy':'Never', 'automountServiceAccountToken':False, 'enableServiceLinks':False,
        'securityContext':{'runAsNonRoot':True,'runAsUser':1000,'runAsGroup':1000,'fsGroup':1000,
                           'fsGroupChangePolicy':'OnRootMismatch','seccompProfile':{'type':'RuntimeDefault'}},
        'volumes':[{'name':'workspace','persistentVolumeClaim':{'claimName':'workspace'}},
                   {'name':'tmp','emptyDir':{'sizeLimit':'64Mi'}}],
        'containers':[{'name':'terminal','image':'localhost/kolmogor-agent:workspace-v2','imagePullPolicy':'Never',
            'command':['node','-e',SHELL_RUNNER,'--',command], 'workingDir':'/workspace',
            'securityContext':{'allowPrivilegeEscalation':False,'readOnlyRootFilesystem':True,'capabilities':{'drop':['ALL']}},
            'resources':{'requests':{'cpu':'25m','memory':'32Mi'},'limits':{'cpu':'1','memory':'256Mi','ephemeral-storage':'128Mi'}},
            'volumeMounts':[{'name':'workspace','mountPath':'/workspace'}, {'name':'tmp','mountPath':'/tmp'}]}],
    }
    job = {'apiVersion':'batch/v1','kind':'Job','metadata':{'generateName':'chat-command-'},
           'spec':{'ttlSecondsAfterFinished':60,'activeDeadlineSeconds':60,'backoffLimit':0,
                   'template':{'metadata':{'labels':{'app':'workspace-terminal'}},'spec':pod}}}
    name = run(kubectl(ns,'create','-f','-','-o','name'),data=json.dumps(job)).stdout.strip()
    try:
        run(kubectl(ns,'wait','--for=condition=complete',name,'--timeout=65s'),timeout=70)
        return json.loads(run(kubectl(ns,'logs',name,'-c','terminal','--limit-bytes=50000')).stdout)
    finally:
        run(kubectl(ns,'delete',name,'--wait=false','--ignore-not-found'),check=False)


def execute(ns, action, *, kubectl, run, container, status):
    if not isinstance(action,dict):
        raise ValueError('Invalid workspace action.')
    tool = action.get('tool')
    if tool == 'terminal' and set(action) == {'tool','command'}:
        return terminal(ns,action['command'],kubectl,run)
    if tool == 'connections' and set(action) == {'tool'}:
        return {'ok':True,'output':json.dumps(status()['providers'])}
    if tool not in (
        'browser_tabs', 'browser_open', 'browser_read', 'browser_click', 'browser_fill', 'browser_press',
        'browser_screenshot', 'browser_click_at', 'browser_press_at', 'browser_choose_account',
        'browser_enter_identifier', 'browser_choose_method', 'browser_resume_sms', 'browser_resend_sms',
    ):
        raise ValueError('Unknown workspace tool.')
    result = run(container(ns,'chrome','node','-e',BROWSER_RUNNER,interactive=True),data=json.dumps(action),timeout=25)
    return json.loads(result.stdout)

