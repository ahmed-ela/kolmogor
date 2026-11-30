import json
import unittest
from unittest.mock import Mock
from tool_runner import ActionProtocol, terminal


class WorkspaceToolTests(unittest.TestCase):
    def test_tool_contract_uses_the_current_marker_and_preserves_the_user_message(self):
        message = 'Keep this whitespace:\n  indented line  \n'
        current = ActionProtocol(lambda _: None)
        previous = ActionProtocol(lambda _: None)
        guide, text = current.prompt(message).split('\n\n', 1)
        self.assertEqual(text, message)
        self.assertIn(current.marker, guide)
        self.assertNotIn(previous.marker, guide)
        self.assertNotIn('GitHub', guide)
        self.assertNotIn('SMS', guide)

    def test_mac_tools_are_advertised_only_for_the_paired_workspace(self):
        protocol = ActionProtocol(lambda _: None)
        self.assertNotIn('imessage_send', protocol.prompt('hello'))
        paired = protocol.prompt('hello', imessage=True)
        self.assertIn('imessage_send', paired)
        self.assertIn('imessage_status', paired)
        self.assertNotIn('macos_shell', paired)
        self.assertNotIn('contacts_list', paired)
        guide = protocol.prompt('hello', imessage=True, contacts=True)
        self.assertIn('contacts_list', guide)
        self.assertIn('contacts_get', guide)
        self.assertNotIn('contacts_delete', guide)

    def test_only_verified_complete_requests_are_routed_and_never_streamed(self):
        shown=[]
        p=ActionProtocol(shown.append)
        reply=p.marker+' {"tool":"connections"}'
        for chunk in [reply[:2],reply[2:10],reply[10:]]:
            p.delta(chunk)
        self.assertEqual(shown,[])
        r={'status':'completed','model':'m','thread':'id','reply':reply}
        self.assertEqual(p.finish(r)['action'],{'tool':'connections'})
        self.assertNotIn('action',p.finish(dict(r,status='failed')))
        with self.assertRaises(ValueError):
            p.finish(dict(r,rerouted=True))
        malformed = dict(r, reply=reply+' extra text', account='me')
        self.assertEqual(p.finish(malformed), {'status':'invalid_action_format','model':'m','thread':'id','account':'me'})
        self.assertEqual(shown, [])
        other=ActionProtocol(shown.append)
        for chunk in ['K','olmogor',' is connected']:
            other.delta(chunk)
        self.assertEqual(''.join(shown),'Kolmogor is connected')
        self.assertEqual(other.finish(r),r)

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

