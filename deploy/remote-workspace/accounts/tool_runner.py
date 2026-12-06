"""Dispatch verified workspace actions into a tenant's browser or a single-use shell pod."""
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent
SHELL_RUNNER = (ROOT / 'terminal-command.cjs').read_text()
DEV_SHELL_RUNNER = (ROOT / 'dev-terminal-command.cjs').read_text()
BROWSER_RUNNER = (ROOT / 'browser-action.cjs').read_text()
DEV_RUNNER_IMAGE = 'localhost/kolmogor-dev:v1'
DEV_EGRESS_EXCEPT = {
    '0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8',
    '169.254.0.0/16', '172.16.0.0/12', '192.168.0.0/16', '224.0.0.0/4', '240.0.0.0/4',
}


def dev_runner_enabled(ns, kubectl, run):
    proc = run(kubectl(ns, 'get', 'secret', 'kolmogor-dev-config', '--ignore-not-found', '-o', 'name'), check=False, timeout=10)
    return proc.returncode == 0 and proc.stdout.strip() == 'secret/kolmogor-dev-config'


def _valid_dev_egress_policy(policy):
    if (policy.get('podSelector') != {'matchLabels': {'app': 'workspace-dev-terminal'}}
            or set(policy.get('policyTypes', [])) != {'Ingress', 'Egress'}
            or policy.get('ingress')):
        return False
    egress = policy.get('egress')
    if not isinstance(egress, list) or len(egress) != 2:
        return False
    dns_ok = False
    https_ok = False
    for rule in egress:
        ports = rule.get('ports') or []
        to = rule.get('to') or []
        if len(to) != 1:
            return False
        target = to[0]
        if 'namespaceSelector' in target and 'podSelector' in target:
            if (target.get('namespaceSelector') == {'matchLabels': {'kubernetes.io/metadata.name': 'kube-system'}}
                    and target.get('podSelector') == {'matchLabels': {'k8s-app': 'kube-dns'}}
                    and {(p.get('port'), p.get('protocol')) for p in ports} == {(53, 'UDP'), (53, 'TCP')}):
                dns_ok = True
        elif 'ipBlock' in target:
            block = target['ipBlock']
            if (block.get('cidr') == '0.0.0.0/0'
                    and set(block.get('except') or []) >= DEV_EGRESS_EXCEPT
                    and len(ports) == 1 and ports[0].get('port') == 443 and ports[0].get('protocol', 'TCP') == 'TCP'):
                https_ok = True
    return dns_ok and https_ok


def dev_terminal(ns, command, kubectl, run):
    if not isinstance(command, str) or not command.strip() or '\0' in command or len(command.encode()) > 4096:
        raise ValueError('Invalid dev terminal command.')
    if not dev_runner_enabled(ns, kubectl, run):
        return {'ok': False, 'output': 'Dev runner is not enrolled for this workspace.'}
    query = kubectl(ns, 'get', 'networkpolicy', 'dev-runner-egress', '--ignore-not-found', '-o', 'json')
    policy_json = run(query).stdout
    if not policy_json.strip():
        run(kubectl(ns, 'apply', '-f', str(ROOT.parent / 'k3s/dev-runner.yaml')))
        policy_json = run(query).stdout
    policy = json.loads(policy_json).get('spec', {})
    if not _valid_dev_egress_policy(policy):
        raise ValueError('Dev runner network isolation is unavailable.')
    pvc = run(kubectl(ns, 'get', 'pvc', 'dev-workspace', '--ignore-not-found', '-o', 'name')).stdout.strip()
    if pvc != 'persistentvolumeclaim/dev-workspace':
        run(kubectl(ns, 'apply', '-f', str(ROOT.parent / 'k3s/dev-runner.yaml')))
    pod = {
        'restartPolicy': 'Never', 'automountServiceAccountToken': False, 'enableServiceLinks': False,
        'securityContext': {'runAsNonRoot': True, 'runAsUser': 1000, 'runAsGroup': 1000, 'fsGroup': 1000,
                            'fsGroupChangePolicy': 'OnRootMismatch', 'seccompProfile': {'type': 'RuntimeDefault'}},
        'volumes': [{'name': 'dev-workspace', 'persistentVolumeClaim': {'claimName': 'dev-workspace'}},
                    {'name': 'tmp', 'emptyDir': {'sizeLimit': '1Gi'}}],
        'containers': [{'name': 'dev-terminal', 'image': DEV_RUNNER_IMAGE, 'imagePullPolicy': 'Never',
            'command': ['node', '-e', DEV_SHELL_RUNNER, '--', command], 'workingDir': '/dev-workspace',
            'envFrom': [{'secretRef': {'name': 'kolmogor-dev-config'}}],
            'securityContext': {'allowPrivilegeEscalation': False, 'readOnlyRootFilesystem': True, 'capabilities': {'drop': ['ALL']}},
            'resources': {'requests': {'cpu': '100m', 'memory': '256Mi'}, 'limits': {'cpu': '2', 'memory': '2Gi', 'ephemeral-storage': '2Gi'}},
            'volumeMounts': [{'name': 'dev-workspace', 'mountPath': '/dev-workspace'}, {'name': 'tmp', 'mountPath': '/tmp'}]}],
    }
    job = {'apiVersion': 'batch/v1', 'kind': 'Job', 'metadata': {'generateName': 'dev-command-'},
           'spec': {'ttlSecondsAfterFinished': 60, 'activeDeadlineSeconds': 600, 'backoffLimit': 0,
                    'template': {'metadata': {'labels': {'app': 'workspace-dev-terminal'}}, 'spec': pod}}}
    name = run(kubectl(ns, 'create', '-f', '-', '-o', 'name'), data=json.dumps(job)).stdout.strip()
    try:
        run(kubectl(ns, 'wait', '--for=condition=complete', name, '--timeout=605s'), timeout=610)
        return json.loads(run(kubectl(ns, 'logs', name, '-c', 'dev-terminal', '--limit-bytes=65536')).stdout)
    finally:
        run(kubectl(ns, 'delete', name, '--wait=false', '--ignore-not-found'), check=False)


def deploy_status(ns, kubectl, run):
    if not dev_runner_enabled(ns, kubectl, run):
        return {'ok': False, 'output': 'Dev runner is not enrolled for this workspace.'}
    control_pods = run(kubectl('kolmogor-control', 'get', 'pod', '-l', 'app=control-plane', '-o', 'json'), check=False, timeout=15)
    auto_cm = run(kubectl('kolmogor-control', 'get', 'configmap', 'kolmogor-auto-deploy-status', '--ignore-not-found', '-o', 'json'), check=False, timeout=15)
    summary = {'controlPlanePods': [], 'autoDeploy': None}
    if control_pods.returncode == 0 and control_pods.stdout.strip():
        data = json.loads(control_pods.stdout)
        for item in data.get('items', []):
            summary['controlPlanePods'].append({
                'name': item.get('metadata', {}).get('name'),
                'phase': item.get('status', {}).get('phase'),
                'images': {c['name']: c['image'] for c in item.get('spec', {}).get('containers', [])},
                'ready': all(cs.get('ready') for cs in item.get('status', {}).get('containerStatuses', [])),
                'restarts': sum(cs.get('restartCount', 0) for cs in item.get('status', {}).get('containerStatuses', [])),
            })
    if auto_cm.returncode == 0 and auto_cm.stdout.strip():
        cm = json.loads(auto_cm.stdout)
        raw_status = (cm.get('data') or {}).get('status.json')
        if raw_status:
            try:
                summary['autoDeploy'] = json.loads(raw_status)
            except Exception:
                summary['autoDeploy'] = {'raw': raw_status[:1000]}
    return {'ok': True, 'output': json.dumps(summary, indent=2)}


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
    if tool == 'dev_terminal' and set(action) == {'tool','command'}:
        return dev_terminal(ns,action['command'],kubectl,run)
    if tool == 'deploy_status' and set(action) == {'tool'}:
        return deploy_status(ns,kubectl,run)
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

