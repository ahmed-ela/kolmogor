import json
import unittest
from unittest.mock import Mock
from tool_runner import execute, terminal


class WorkspaceToolTests(unittest.TestCase):
    def test_visual_and_identifier_requests_route_to_tenant_chrome(self):
        for name in ['browser_screenshot', 'browser_click_at', 'browser_press_at', 'browser_enter_identifier']:
            with self.subTest(name=name):
                container = Mock(return_value=['fixture-browser'])
                run = Mock(return_value=Mock(stdout='{"ok":true,"output":"fixture"}'))
                self.assertTrue(execute('tenant', {'tool': name}, kubectl=None, run=run, container=container, status=None)['ok'])
                self.assertEqual(container.call_args.args[:2], ('tenant', 'chrome'))
                self.assertEqual(json.loads(run.call_args.kwargs['data']), {'tool': name})

    def test_jobs_use_only_owner_volume_drop_privileges_and_do_not_retry(self):
        ns='tenant'
        policy={'spec':{'podSelector':{'matchLabels':{'app':'workspace-terminal'}},'policyTypes':['Ingress','Egress']}}
        run=Mock(side_effect=[Mock(stdout=json.dumps(policy)),Mock(stdout='job.batch/chat-command-fixture'),Mock(),
                              Mock(stdout=json.dumps({'ok':True,'output':'ok'})),Mock()])
        kube=lambda namespace,*args: [namespace,*args]
        result=terminal(ns,'printf fixture',kube,run)
        self.assertTrue(result['ok'])
        spec=json.loads(run.call_args_list[1].kwargs['data'])['spec']
        pod=spec['template']['spec']
        self.assertEqual(spec['backoffLimit'],0)
        self.assertFalse(pod['automountServiceAccountToken'])
        self.assertEqual([v['name'] for v in pod['volumes']],['workspace','tmp'])
        self.assertTrue(pod['containers'][0]['securityContext']['readOnlyRootFilesystem'])
        self.assertEqual(pod['containers'][0]['command'][-2:],['--','printf fixture'])
        self.assertTrue(all(c.args[0][0]==ns for c in run.call_args_list))
        policy['spec']['egress']=[{}]
        run=Mock(return_value=Mock(stdout=json.dumps(policy)))
        with self.assertRaisesRegex(ValueError,'isolation'):
            terminal(ns,'exit 0',kube,run)
        run.assert_called_once()

