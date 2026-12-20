type ActivityText = { title: string; detail: string };
type ObjectValue = Record<string, unknown>;

function object(value: unknown): ObjectValue | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
    ? value as ObjectValue : null;
}
function count(value: unknown): value is number {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0;
}
function duration(milliseconds: number): string {
  const seconds = Math.floor(milliseconds / 1000);
  return seconds < 60 ? `${seconds}s` : `${Math.floor(seconds / 60)}m ${seconds % 60}s`;
}

function outputLanePhase(value: unknown): 'prepare' | 'send' | 'refresh' | 'closed_unsent' | 'unknown' | null {
  switch (value) {
    case 'prepare_sdk':
    case 'prepare_native':
    case 'prepare_recovery':
    case 'prepare_checks':
    case 'owner_intent':
    case 'owner_native':
    case 'prepare_recovery_scope':
    case 'prepare_recovery_context':
    case 'prepare_recovery_quota_open':
    case 'prepare_recovery_quota_lock':
    case 'prepare_recovery_before':
    case 'prepare_recovery_after':
    case 'prepare_recovery_store':
    case 'prepare_recovery_final':
    case 'prepare_recovery_namespace_scan':
    case 'prepare_recovery_namespace_validation':
    case 'prepare_recovery_snapshot_scan':
    case 'prepare_recovery_exemption':
    case 'prepare_recovery_legacy_scan':
    case 'prepare_recovery_namespace_pending':
    case 'prepare_recovery_snapshot_pending':
    case 'prepare_recovery_legacy_pending':
    case 'prepare_recovery_unfinished_capture':
    case 'prepare_recovery_unjoined_capture':
    case 'snapshot':
      return 'prepare';
    case 'complete':
      return 'refresh';
    case 'prepare':
    case 'send':
    case 'refresh':
    case 'closed_unsent':
    case 'unknown':
      return value;
    default:
      return null;
  }
}

// The agent reports up to eight worker lanes, including older four-lane snapshots.
// This display limit never grants work or implies a completion count.
const MAX_OBSERVED_LANES = 8;

// This describes observed owned creation work, never remaining-file totals,
// file contents, upload success or the completion of a file-manager copy.
export function windowsDriveActivityText(value: unknown): ActivityText {
  const unavailable = {
    title: 'Drive upload activity unavailable',
    detail: 'The agent has no current activity observation for this drive. Pending files and cloud completion remain unconfirmed.',
  };
  const outer = object(value);
  if (!outer || outer.state !== 'observed' || !count(outer.observation_age_ms)
    || typeof outer.owner_step_in_progress !== 'boolean') return unavailable;
  const activity = object(outer.activity);
  if (!activity || typeof activity.held !== 'boolean' || !Array.isArray(activity.lanes)
    || activity.lanes.length > MAX_OBSERVED_LANES || !count(activity.waiting_batches)
    || !count(activity.queued_hints) || !count(activity.cursor_remaining)
    || !count(activity.pending_files)) return unavailable;
  let files = 0;
  let folders = 0;
  let other = 0;
  let held = 0;
  const phases = { prepare: 0, send: 0, refresh: 0, closed_unsent: 0 };
  let oldest: number | null = null;
  for (const raw of activity.lanes) {
    const lane = object(raw);
    if (!lane || typeof lane.active !== 'boolean' || typeof lane.held !== 'boolean'
      || typeof lane.kind !== 'string' || !['file', 'directory', 'other'].includes(lane.kind)
      || typeof lane.phase !== 'string') return unavailable;
    const phase = outputLanePhase(lane.phase);
    if (phase === null
      || (lane.age_since_accepted_ms !== null && !count(lane.age_since_accepted_ms))) return unavailable;
    if (!lane.active) continue;
    if (lane.held) { held++; continue; }
    if (lane.kind === 'file') files++;
    else if (lane.kind === 'directory') folders++;
    else other++;
    if (phase !== 'unknown') phases[phase]++;
    if (count(lane.age_since_accepted_ms)) oldest = Math.max(oldest ?? 0, lane.age_since_accepted_ms);
  }
  const operations = [
    files ? `${files} file operation${files === 1 ? '' : 's'}` : '',
    folders ? `${folders} folder operation${folders === 1 ? '' : 's'}` : '',
    other ? `${other} other operation${other === 1 ? '' : 's'}` : '',
  ].filter(Boolean);
  const parts: string[] = [];
  if (operations.length) parts.push(`Last observed: ${operations.join(', ')}.`);
  else if (activity.waiting_batches || activity.queued_hints || activity.cursor_remaining || activity.pending_files) {
    parts.push('Drive changes were waiting to be processed at the last observation.');
  } else parts.push('No active file uploads or folder creation were reported in the last observation.');
  if (held) parts.push(`Retained operations needing review: ${held}.`);
  if (phases.prepare) parts.push(`Preparing: ${phases.prepare}.`);
  if (phases.send) parts.push(`Sending and checking uploads: ${phases.send}.`);
  if (phases.refresh) parts.push(`Checking final state: ${phases.refresh}.`);
  if (phases.closed_unsent) parts.push(`Closed before sending: ${phases.closed_unsent}.`);
  if (outer.owner_step_in_progress) parts.push('The agent was processing a drive update.');
  if (oldest !== null) parts.push(`Oldest accepted task: ${duration(oldest)}, including waiting.`);
  parts.push(`Observed ${duration(outer.observation_age_ms)} ago. Remaining files and cloud completion are unconfirmed.`);
  return { title: activity.held || held ? 'Drive creation needs attention' : 'Drive upload and folder activity', detail: parts.join(' ') };
}
