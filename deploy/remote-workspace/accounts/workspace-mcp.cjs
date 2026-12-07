// Standalone stdio MCP server used by the hosted provider CLIs. It records a
// proposal only. The account service verifies the turn and owns every dispatch.
const fs = require('node:fs');
const path = require('node:path');

function definitions({imessage, contacts, devRunner, macosRunner}) {
  const str = {type:'string'};
  const ref = {tab:str, url:str, ref:str};
  const target = {...ref, label:str};
  const tools = [];
  function add(name, properties, description, required = Object.keys(properties)) {
    tools.push({name, description, inputSchema:{type:'object',properties,required,additionalProperties:false}});
  }
  add('connections', {}, 'Workspace provider connection status.');
  add('terminal', {command:str}, 'Bash in the persistent workspace. No external network.');
  if (devRunner) {
    add('dev_terminal', {command:str}, 'Bash in the reproducible Linux dev container (/dev-workspace) with Git, GitHub CLI, Node, Python, and public HTTPS access (no cluster/host access).');
    add('deploy_status', {}, 'Read the latest t5810-u01 automated control-plane deploy status and live running container tags.');
  }
  if (macosRunner) {
    add('macos_terminal', {command:str}, 'Bash in the paired reproducible macOS Tart dev VM (~/dev) with Apple Silicon macOS, Swift/Xcode, Node, Bun, Python, Git, and GitHub CLI.');
    add('macos_status', {}, 'Check paired macOS Tart dev VM connection status and installed toolchain versions.');
  }
  add('browser_tabs', {}, 'Tabs in workspace Chrome.');
  add('browser_open', {url:str}, 'Open a website in workspace Chrome.');
  add('browser_navigate', {tab:str,url:str}, 'Navigate an existing workspace Chrome tab to a new URL.');
  add('browser_read', {
    tab:str,
    url:str,
    query:str,
    view:{type:'string',enum:['overview','content','all','links']},
    offset:{type:'integer',minimum:0},
  }, 'Read the current page, controls, headings, text, and available sign-in actions. Use query to search large pages (like Gmail/Calendar), view="content" for full readable text, and offset to paginate.', ['tab','url']);
  add('browser_click', target, 'Use the Chrome mouse to click an observed control.');
  add('browser_fill', {...target,text:str}, 'Fill an observed editable control (input, textarea, select, date/time, or contenteditable).');
  add('browser_press', {...target,key:{enum:['Enter','Escape','Space','Tab','Backspace','ArrowUp','ArrowDown','ArrowLeft','ArrowRight'],type:'string'}}, 'Use the Chrome keyboard on an observed control.');
  add('browser_scroll', {
    tab:str,
    url:str,
    direction:{type:'string',enum:['up','down','top','bottom']},
    amount:{type:'integer',minimum:1,maximum:20000},
  }, 'Scroll the page or main scrollable pane to reveal more content or controls.', ['tab','url','direction']);
  add('browser_wait', {
    tab:str,
    url:str,
    text:str,
    timeout_ms:{type:'integer',minimum:200,maximum:30000},
  }, 'Wait for a page to finish loading or for specific visible text to appear.', ['tab','url']);
  add('browser_close', {tab:str}, 'Close a workspace Chrome tab.');
  const coordinate = {type:'integer',minimum:0,maximum:4095};
  const point = {...ref,x:coordinate,y:coordinate};
  add('browser_screenshot',{tab:str,url:str},'See the current ordinary page as an image when a page read misses visual controls. Coordinates are viewport pixels from the top left.');
  add('browser_click_at',point,'Click a visible point from the last screenshot in this turn. Refresh the screenshot after an action.');
  add('browser_press_at',{...point,key:{type:'string',enum:['Enter','Escape','Space','Tab','Backspace','ArrowUp','ArrowDown','ArrowLeft','ArrowRight']}},'Press a navigation key on the focusable visual target at this screenshot point.');
  for (const name of ['browser_choose_account','browser_enter_identifier','browser_choose_method','browser_resume_sms','browser_resend_sms'])
    add(name, ref, 'Sign-in action offered by the current browser read.');
  if (imessage) {
    add('imessage_status', {}, 'Paired Messages worker status.');
    add('imessage_send', {recipient:str,text:str}, 'Send an explicitly requested iMessage to an exact recipient. Acceptance confirms submission only.');
  }
  if (contacts) {
    const offset = {type:'integer',minimum:0};
    add('contacts_list', {query:str,offset}, 'Search or list Apple Contacts.', []);
    add('contacts_get', {id:str,name:str,offset}, 'Contact details for an observed identifier and name.', ['id','name']);
  }
  return tools;
}

async function serve(dir) {
  const tools = dir ? JSON.parse(fs.readFileSync(path.join(dir,'tools.json'),'utf8')) : [];
  const input = require('node:readline').createInterface({input:process.stdin,crlfDelay:Infinity});
  for await (const line of input) {
    const rpc = JSON.parse(line);
    if (rpc.id === undefined) continue;
    let result, error;
    switch (rpc.method) {
      case 'initialize':
        result={protocolVersion:rpc.params.protocolVersion,capabilities:{tools:{}},serverInfo:{name:'kolmogor',version:'1'}};
        break;
      case 'ping': result={}; break;
      case 'tools/list': result={tools}; break;
      case 'tools/call': {
        const {name,arguments:args={}}=rpc.params;
        const spec=tools.find(tool=>tool.name===name)?.inputSchema;
        if (!spec || !args || typeof args!=='object' || Array.isArray(args) ||
            !spec.required.every(key=>Object.hasOwn(args,key)) ||
            !Object.entries(args).every(([key,value])=>{
              if (!Object.hasOwn(spec.properties,key)) return false;
              const field=spec.properties[key];
              return field.type==='integer' ? Number.isSafeInteger(value) && value>=field.minimum && (field.maximum===undefined || value<=field.maximum) :
                typeof value==='string' && (!field.enum || field.enum.includes(value));
            }) ||
            Buffer.byteLength(JSON.stringify(args))>131072) {
          error={code:-32602,message:'Invalid tool arguments.'}; break;
        }
        try {
          const id = require('node:crypto').randomUUID();
          fs.writeFileSync(path.join(dir,'proposal.json'),JSON.stringify({id,action:{tool:name,...args}}),{flag:'wx',mode:0o600});
          result={content:[{type:'text',text:JSON.stringify({status:'pending_dispatch',id})}]};
        } catch (err) {
          if (err.code !== 'EEXIST') throw err;
          result={isError:true,content:[{type:'text',text:'{"status":"another_action_pending"}'}]};
        }
        break;
      }
      default: error={code:-32601,message:'Method not found.'};
    }
    process.stdout.write(JSON.stringify({jsonrpc:'2.0',id:rpc.id,...(error?{error}:{result})})+'\n');
  }
}

module.exports={definitions};
if (require.main===module) serve(process.argv[2] || process.env.KOLMOGOR_TOOL_TURN).catch(()=>{process.exitCode=1;});
