export interface DoneInfo {
  id: string;
  at: number;
}

export interface SessionNode {
  id: string;
  cliSessionId: string;
  title: string;
  cwd: string;
  originCwd: string;
  workspace: string;
  lastActivityAt: number;
  sortAt: number;
  archived: boolean;
  status: string;
  model: string;
  permissionMode: string;
  scheduledTaskId?: string;
  children: SessionNode[];
}

export interface ScheduleRun {
  session: string;
  title: string;
  status: string;
  startedAt: number;
  lastActivityAt: number;
  summary: string;
  archived: boolean;
}

export interface ScheduleTask {
  id: string;
  title: string;
  description: string;
  enabled: boolean;
  cron: string;
  fireAt: number;
  nextRunAt: number;
  lastRunAt: number;
  createdAt: number;
  cwd: string;
  workspace: string;
  runs: ScheduleRun[];
}

export interface SchedulesResp {
  ok: boolean;
  tasks?: ScheduleTask[];
  error?: string;
}

export interface ScheduleCreateReq {
  text: string;
}

export interface ScheduleOpResp {
  ok: boolean;
  id?: string;
  error?: string;
}

export interface Workspace {
  path: string;
  name: string;
  sessions: SessionNode[];
}

export interface LayoutSection {
  kind: string;
  id: string;
  name: string;
  sessions?: SessionNode[];
  workspaces?: Workspace[];
}

export interface SessionsResp {
  ok: boolean;
  layout: LayoutSection[];
  archived: SessionNode[];
  error?: string;
}

export interface ImgRef {
  media_type: string;
  ref: string;
}

export interface FileRef {
  path: string;
  name: string;
  image: boolean;
}

export interface AttachFile {
  name: string;
  size: number;
  data_b64: string;
}

export interface SharePayload {
  text: string;
  uris: string[];
}

export interface ActivityInfo {
  tool?: string;
  label?: string;
  startedAt?: number;
}

export interface ActSummary {
  edited: number;
  created: number;
  commands: number;
  stuck: number;
  other: number;
  added: number;
  removed: number;
}

export interface TodoItem {
  content: string;
  status: string;
}

export interface NextAction {
  label: string;
  action?: string;
}

export interface Msg {
  role: string;
  kind: string;
  text?: string;
  caption?: string;
  files?: FileRef[];
  images?: ImgRef[];
  ts?: string;
  chars?: number;
  truncated?: boolean;
  parts?: number;
  status?: string;
  todos?: TodoItem[];
  recap?: string;
  ask?: string;
  actions?: NextAction[];
  name?: string;
  acts?: ActSummary;
}

export interface SessionMeta {
  id?: string;
  title?: string;
  status?: string;
}

export interface TranscriptResp {
  ok: boolean;
  total: number;
  start: number;
  messages: Msg[];
  session?: SessionMeta;
  status?: string;
  activity?: ActivityInfo | null;
  error?: string;
}

export interface SendResp {
  ok: boolean;
  error?: string;
  via?: string;
  method?: string;
}

export interface OkResp {
  ok: boolean;
  name?: string;
  error?: string;
}

export interface ActionsResp {
  ok: boolean;
  actions?: string[];
  error?: string;
}

export interface NewResp {
  ok: boolean;
  session?: string;
  sent?: boolean;
  draft?: boolean;
  error?: string;
}

export interface PushHelloEvent {
  ok?: boolean;
  seq?: number;
  epoch?: string;
  sessionsVersion?: number;
  session?: string;
  total?: number;
  status?: string;
  title?: string;
  gone?: boolean;
  activity?: ActivityInfo | null;
}

export interface PushTranscriptEvent {
  seq?: number;
  session?: string;
  start?: number;
  total?: number;
  messages?: Msg[];
  status?: string;
  title?: string;
  reset?: boolean;
  gone?: boolean;
  activity?: ActivityInfo | null;
}

export interface PushSchedulesEvent {
  tasks?: ScheduleTask[];
}

export interface PushSessionsEvent {
  seq?: number;
  version?: number;
  layout?: LayoutSection[];
  archived?: SessionNode[];
}
