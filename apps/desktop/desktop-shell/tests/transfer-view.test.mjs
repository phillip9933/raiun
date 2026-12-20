import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import vm from 'node:vm';
import ts from 'typescript';

const main = await readFile(new URL('../src/main.ts', import.meta.url), 'utf8');
const presentationSource = await readFile(new URL('../src/transfer-presentation.ts', import.meta.url), 'utf8');
const presentation = await import(`data:text/javascript;base64,${Buffer.from(ts.transpileModule(presentationSource, {compilerOptions:{target:ts.ScriptTarget.ES2022,module:ts.ModuleKind.ES2022}}).outputText).toString('base64')}`);
const page = main.slice(main.indexOf('function transfersPage()'), main.indexOf('function validateVaultEditLatest('));
const card = main.slice(main.indexOf('function transferCard('), main.indexOf('async function loadPendingOfflineWrites('));
const issueSource = await readFile(new URL('../src/activity-issue-dismissals.ts', import.meta.url), 'utf8');
const {activityIssueRecordKey} = await import('data:text/javascript;base64,' + Buffer.from(ts.transpileModule(issueSource, {compilerOptions:{target:ts.ScriptTarget.ES2022,module:ts.ModuleKind.ES2022}}).outputText).toString('base64'));
const scope = main.slice(main.indexOf('function activityIssueScopeIdentity('), main.indexOf('function recentTransferIssueCount('));
const script = ts.transpileModule(page + card + scope, {compilerOptions:{target:ts.ScriptTarget.ES2022}}).outputText;
const escape = text => String(text).replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;').replaceAll('"','&quot;');
function view(filter, transfers, connected = true, workspace = 'activity', dismissed = new Set()) {
  const context = vm.createContext({
    ...presentation,
    state: {transferWorkspace:workspace,transferFilter:filter,transfers,agentReachable:true,accountEpoch:1,
      selectedAccount:'fixture',status:{connected,server:'https://example.invalid'}},
    activityIssueRecordKey, activityIssueNotice:'', windowsDriveActivityPanel:()=>'',
    activityIssueDismissals:{matchesScope:identity=>identity===JSON.stringify(['fixture','https://example.invalid',null]),has:key=>dismissed.has(key)},
    pendingWritesUi:{accountEpoch:0,pendingCount:0,conflictCount:0},
    featureAvailable:()=>true, connectionMode:()=>connected?'connected':'offline_reconnecting',
    isWindowsAgentStatus:()=>false, pendingOfflineWritesSection:()=>'<div>Separate retained edits</div>',
    vaultAppFeaturesAvailable:()=>false, connectionFailureDetails:()=>'', esc:escape,
    svg:name=>`<span>${name}</span>`, lastPath:path=>path.split('/').at(-1),
    selectedAccountLabel:()=> 'Synthetic account', spaceName:()=> 'Synthetic space', formatBytes:n=>`${n} bytes`
  });
  vm.runInContext(script, context);
  return vm.runInContext('transfersPage()', context);
}
const rows = [
  {id:1,path:'/queued.txt',state:'queued',direction:'upload'},
  {id:2,path:'/checking.txt',state:'confirming_upload',direction:'upload',origin:'provider'},
  {id:3,path:'/future.txt',state:'future_state',direction:'sideways'},
  {id:4,path:'/cancelled.txt',state:'cancelled',direction:'download'},
  {id:5,updated_at:10,path:'/<unsafe>.txt',state:'failed',error:'<script>bad</script>'}
];
test('provider filters retain unknown states and keep saved files in a separate workspace',()=>{
  const active=view('active',rows), attention=view('attention',rows), history=view('all',rows);
  assert.match(active,/Confirming cloud copy/);
  assert.match(active,/Cloud drive/);
  assert.match(view('active',[{...rows[1],state:'verifying',direction:'download'}]),/Checking cloud copy/);
  assert.doesNotMatch(active,/future\.txt/);
  assert.match(attention,/future\.txt/);
  assert.match(attention,/Status unavailable/);
  assert.match(attention,/aria-label="Provider activity"/);
  assert.doesNotMatch(attention,/arrowDown/);
  assert.match(attention,/&lt;unsafe&gt;\.txt/);
  assert.match(attention,/&lt;script&gt;bad&lt;\/script&gt;/);
  assert.match(history,/Cancelled/);
  assert.match(history,/does not mean the cloud copy completed/);
  for(const html of [active,attention,history]) {
    assert.match(html,/data-transfer-workspace="saved" aria-pressed="false"/);
    assert.doesNotMatch(html,/Separate retained edits/);
  }
  assert.match(view('all',rows,true,'saved'),/Separate retained edits/);
});
test('a dismissed issue remains restorable in All and a changed record needs attention again',()=>{
  const dismissed = new Set([activityIssueRecordKey(rows[4])]);
  const attention = view('attention',rows,true,'activity',dismissed);
  assert.doesNotMatch(attention,/unsafe/);
  assert.match(attention,/future\.txt/);
  assert.match(attention,/Needs attention<span class="tab-badge">1/);
  const all = view('all',rows,true,'activity',dismissed);
  assert.match(all,/data-restore-activity-issue=/);
  assert.match(all,/&lt;unsafe&gt;/);
  assert.match(view('attention',[{...rows[4],updated_at:11}],true,'activity',dismissed),/data-dismiss-activity-issue=/);
});
test('counts and pressed filter describe actual rows, and disconnects do not present stale counts as current',()=>{
  const html=view('attention',rows);
  assert.match(html,/data-filter="attention" aria-pressed="true">Needs attention<span class="tab-badge">2/);
  assert.doesNotMatch(html,/role="tablist"/);
  assert.doesNotMatch(view('active',rows,false),/tab-badge/);
  assert.match(view('all',[]),/No recent provider activity/);
});
