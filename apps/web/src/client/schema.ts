import { Schema } from "effect";
import { AccessSnapshot, PageSyncResponse, StoredBlock, StoredWorkspace, StoredWorkspaceUser } from "db-js";
import { BlockType, TableCellValue, TableFieldType, TextSpan, type Wire } from "protocol-js";

/** What the server sends the client, as schemas its answers are decoded with (`Api`, `Realtime`). */

const Str = Schema.String;
const Num = Schema.Number;
const Bool = Schema.Boolean;
const Unknown = Schema.Unknown;
const opt = Schema.optional;
const nullable = Schema.NullOr;
const Dict = Schema.Record(Str, Unknown);

// Sessions

export const AuthResponse = Schema.Struct({
  token: opt(nullable(Str)),
  workspaceUser: StoredWorkspaceUser,
  workspace: StoredWorkspace,
});

export const AuthConfigResponse = Schema.Struct({
  registrationAllowed: Bool,
  setupRequired: Bool,
});
export type AuthConfigResponse = Wire<typeof AuthConfigResponse>;

export const AuthMethod = Schema.Struct({ id: Str, name: Str });
export type AuthMethod = Wire<typeof AuthMethod>;
export const PasswordLoginPolicy = Schema.Literals(["allowed", "owner_recovery"]);
export type PasswordLoginPolicy = typeof PasswordLoginPolicy.Type;
export const AuthMethodsResponse = Schema.Struct({ methods: Schema.Array(AuthMethod), passwordLogin: PasswordLoginPolicy });
export type AuthMethodsResponse = Wire<typeof AuthMethodsResponse>;
export const WorkspaceAuthenticationPolicy = Schema.Literals(["password_or_sso", "sso_required"]);
export type WorkspaceAuthenticationPolicy = typeof WorkspaceAuthenticationPolicy.Type;

export const PersonCard = Schema.Struct({ id: Str, name: Str, avatar: opt(nullable(Str)), agent: opt(Bool), app: opt(Bool) });
export type PersonCard = Wire<typeof PersonCard>;

export const SearchKind = Schema.Literals(["page", "table", "row", "channel", "message", "app", "agent"]);
export type SearchKind = typeof SearchKind.Type;

export const SearchResult = Schema.Struct({
  id: Str,
  kind: SearchKind,
  entityId: Str,
  resourceId: Str,
  spaceId: Str,
  title: Str,
  titleHighlight: opt(Str),
  snippet: Str,
  icon: nullable(Str),
  parentTitle: nullable(Str),
  tableId: nullable(Str),
  rowNumber: nullable(Num),
  conversationId: nullable(Str),
  threadId: nullable(Str),
  parentMessageId: nullable(Str),
  authorName: nullable(Str),
  updatedAt: nullable(Str),
});
export type SearchResult = Wire<typeof SearchResult>;

export const SearchResponse = Schema.Struct({
  query: Str,
  backend: Str,
  results: Schema.Array(SearchResult),
});
export type SearchResponse = Wire<typeof SearchResponse>;

// Single sign-on connections

export const AuthConnectionStatus = Schema.Literals(["draft", "active", "disabled"]);
export type AuthConnectionStatus = typeof AuthConnectionStatus.Type;

export const OidcGroupMapping = Schema.Struct({
  id: Str,
  externalGroup: Str,
  groupId: Str,
  groupName: nullable(Str),
});
export type OidcGroupMapping = Wire<typeof OidcGroupMapping>;

export const OidcGroupMappingPreview = Schema.Struct({
  groupClaim: Str,
  inputGroups: Schema.Array(Str),
  matchedGroups: Schema.Array(
    Schema.Struct({
      groupId: Str,
      groupName: Str,
      matchedBy: Schema.Array(Str),
    }),
  ),
  unmatchedExternalGroups: Schema.Array(Str),
});
export type OidcGroupMappingPreview = Wire<typeof OidcGroupMappingPreview>;

export const ScimTokenSummary = Schema.Struct({
  id: Str,
  name: Str,
  prefix: Str,
  createdAt: Str,
  lastUsedAt: nullable(Str),
});
export type ScimTokenSummary = Wire<typeof ScimTokenSummary>;

export const ScimTokenCreated = Schema.Struct({
  token: ScimTokenSummary,
  secret: Str,
});
export type ScimTokenCreated = Wire<typeof ScimTokenCreated>;

export const OidcConnection = Schema.Struct({
  id: Str,
  name: Str,
  status: AuthConnectionStatus,
  jitProvisioning: Bool,
  syncProfileOnLogin: opt(Bool),
  issuer: Str,
  clientId: Str,
  scopes: Schema.Array(Str),
  claimMappings: opt(Schema.Record(Str, Str)),
  authParams: opt(Schema.Record(Str, Str)),
  rpInitiatedLogout: opt(Bool),
  endSessionEndpoint: opt(Str),
  hasClientSecret: Bool,
  redirectUri: opt(Str),
  backchannelLogoutUri: opt(Str),
  lastTestedAt: opt(nullable(Str)),
  lastTestError: opt(nullable(Str)),
  linkedUserCount: opt(Num),
  groupMappings: opt(Schema.Array(OidcGroupMapping)),
});
export type OidcConnection = Wire<typeof OidcConnection>;

export const SsoRolloutMember = Schema.Struct({
  id: Str,
  name: nullable(Str),
  email: nullable(Str),
  accountType: Schema.Literals(["member", "guest"]),
});
export type SsoRolloutMember = Wire<typeof SsoRolloutMember>;

export const SsoRolloutSummary = Schema.Struct({
  activeConnectionCount: Num,
  totalActiveMembers: Num,
  linkedSsoMembers: Num,
  unlinkedMemberCount: Num,
  unlinkedMembers: Schema.Array(SsoRolloutMember),
  activePasswordSessions: Num,
  ownerCount: Num,
});
export type SsoRolloutSummary = Wire<typeof SsoRolloutSummary>;

export const AuthenticationSettingsResponse = Schema.Struct({
  authenticationPolicy: WorkspaceAuthenticationPolicy,
  connections: Schema.Array(OidcConnection),
  rolloutSummary: opt(SsoRolloutSummary),
  scimBaseUrl: opt(Str),
  scimTokens: opt(Schema.Array(ScimTokenSummary)),
});
export type AuthenticationSettingsResponse = Wire<typeof AuthenticationSettingsResponse>;

export const ActiveSession = Schema.Struct({
  id: Str,
  authMethod: Schema.Literals(["password", "oidc", "unknown"]),
  connectionName: nullable(Str),
  userAgent: nullable(Str),
  createdAt: Str,
  lastSeenAt: Str,
  expiresAt: Str,
  current: Bool,
});
export type ActiveSession = Wire<typeof ActiveSession>;

export const AuthIdentitySummary = Schema.Struct({
  id: Str,
  type: Schema.Literals(["password", "oidc"]),
  connectionId: nullable(Str),
  connectionName: nullable(Str),
  connectionStatus: nullable(Schema.Literals(["draft", "active", "disabled"])),
  externalSubject: Str,
  createdAt: Str,
  canUnlink: Bool,
});
export type AuthIdentitySummary = Wire<typeof AuthIdentitySummary>;

export const MemberAuthOverview = Schema.Struct({
  canManage: Bool,
  identities: Schema.Array(AuthIdentitySummary),
  sessions: Schema.Array(ActiveSession),
});
export type MemberAuthOverview = Wire<typeof MemberAuthOverview>;

export type OidcConnectionInput = {
  name: string;
  issuer: string;
  clientId: string;
  clientSecret?: string;
  scopes: string[];
  jitProvisioning: boolean;
  syncProfileOnLogin?: boolean;
  claimMappings?: Record<string, string>;
  authParams?: Record<string, string>;
  rpInitiatedLogout?: boolean;
  endSessionEndpoint?: string;
};

// Page history and branches

/** A block as page history stores it: content only, text rendered. */
export const HistoryBlock = Schema.Struct({
  type: BlockType,
  alive: Bool,
  parentId: nullable(Str),
  children: Schema.Array(Str),
  properties: Dict,
  text: Str,
  textSpans: Schema.Array(TextSpan),
});
export type HistoryBlock = Wire<typeof HistoryBlock>;
export const HistoryBlockWithId = Schema.Struct({ ...HistoryBlock.fields, id: Str });

/** One block an update changed: as it was before the update's first change and after its last. */
export const HistoryEdit = Schema.Struct({
  blockId: Str,
  kind: Schema.Literals(["created", "changed", "deleted"]),
  before: nullable(HistoryBlock),
  after: HistoryBlock,
});
export type HistoryEdit = Wire<typeof HistoryEdit>;

/** One entry in a page's update list: an author's stretch of editing. */
export const HistoryEntry = Schema.Struct({
  id: Str,
  actor: nullable(Schema.Struct({ id: Str, name: Str })),
  startedAt: Str,
  endedAt: Str,
  edits: Schema.Array(HistoryEdit),
});
export type HistoryEntry = Wire<typeof HistoryEntry>;

/** A copy of a page edited on its own and merged back; see `Backend.Branches`. */
export const Branch = Schema.Struct({
  id: Str,
  name: Str,
  kind: Schema.Literals(["manual", "offline", "agent"]),
  status: Schema.Literals(["open", "merged", "closed"]),
  pageId: Str,
  branchPageId: Str,
  createdBy: nullable(Schema.Struct({ id: Str, name: Str })),
  /** The original page's title; only on the branch a page is a copy of. */
  pageTitle: opt(nullable(Str)),
  insertedAt: Str,
});
export type Branch = Wire<typeof Branch>;

/** `type`, `alive`, `place`, `text` or `property:<key>`. */
export type ConflictField = string;

/** A change the original (main) and the branch made differently, with each one's value. */
export const BranchConflict = Schema.Struct({ blockId: Str, field: Str, base: Unknown, main: Unknown, branch: Unknown });
export type BranchConflict = Wire<typeof BranchConflict>;

export type ConflictChoice = { blockId: string; field: ConflictField } & (
  | { choice: "main" | "branch" }
  | { choice: "value"; spans: TextSpan[] }
);

/** Merged, or the conflicts and the merged page (in original ids) to resolve them on. */
export const BranchMergeResult = Schema.Union([
  Schema.Struct({ status: Schema.Literal("ok"), branch: Branch }),
  Schema.Struct({ status: Schema.Literal("conflicts"), conflicts: Schema.Array(BranchConflict), blocks: Schema.Array(HistoryBlockWithId) }),
  /** A page changed since the preview whose `version` was sent; nothing was written. */
  Schema.Struct({ status: Schema.Literal("stale") }),
]);
export type BranchMergeResult = Wire<typeof BranchMergeResult>;

/** A change a merge or update makes; a deleted block reads after `afterId` (null: after the title). */
export const BranchChange = Schema.Struct({ ...HistoryEdit.fields, afterId: nullable(Str) });
export type BranchChange = Wire<typeof BranchChange>;

export const BranchPreview = Schema.Struct({
  /** Both pages as this preview read them; merging with it refuses if either changed since. */
  version: Str,
  conflicts: Schema.Array(BranchConflict),
  blocks: Schema.Array(HistoryBlockWithId),
  changes: Schema.Array(BranchChange),
});
export type BranchPreview = Wire<typeof BranchPreview>;

/** How much history the workspace keeps; see `Backend.Workspaces.HistorySettings`. */
export const HistoryLimits = Schema.Struct({ textHistoryWindowSeconds: Num, textStateMaxBytes: Num, historyWindowDays: Num });
export type HistoryLimits = Wire<typeof HistoryLimits>;
export const HistorySettings = Schema.Struct({
  ...HistoryLimits.fields,
  defaults: HistoryLimits,
  minimums: HistoryLimits,
  maximums: opt(Schema.Struct({ historyWindowDays: opt(Num) })),
});
export type HistorySettings = Wire<typeof HistorySettings>;

export const WorkspaceUsageCategories = Schema.Struct({
  pagesBytes: Num,
  tablesBytes: Num,
  appsBytes: Num,
  messagesBytes: Num,
  historyBytes: Num,
  agentsBytes: Num,
  deletedBytes: Num,
  filesBytes: Num,
});
export type WorkspaceUsageCategories = Wire<typeof WorkspaceUsageCategories>;

export const DeletedStorageSummary = Schema.Struct({
  bytes: Num,
  blocksCount: Num,
  rowsCount: Num,
  messagesCount: Num,
});
export type DeletedStorageSummary = Wire<typeof DeletedStorageSummary>;

export const FileStorageBreakdown = Schema.Struct({
  sharedBytes: Num,
  appsBytes: Num,
  privateBytes: Num,
  unreferencedBytes: Num,
  unreferencedCount: Num,
});
export type FileStorageBreakdown = Wire<typeof FileStorageBreakdown>;

export const SharedSpaceUsage = Schema.Struct({
  spaceId: Str,
  name: Str,
  dbBytes: Num,
  fileBytes: Num,
  totalBytes: Num,
});
export type SharedSpaceUsage = Wire<typeof SharedSpaceUsage>;

export const PersonalSpaceUsage = Schema.Struct({
  spaceId: Str,
  ownerUserId: nullable(Str),
  ownerName: Str,
  ownerEmail: nullable(Str),
  dbBytes: Num,
  fileBytes: Num,
  totalBytes: Num,
});
export type PersonalSpaceUsage = Wire<typeof PersonalSpaceUsage>;

export const TopSharedResourceUsage = Schema.Struct({
  id: Str,
  type: Str,
  name: Str,
  spaceId: Str,
  spaceName: Str,
  itemCount: opt(Num),
  deletedCount: opt(Num),
  codeBytes: opt(Num),
  dbBytes: opt(Num),
  fileBytes: opt(Num),
  bytes: Num,
});
export type TopSharedResourceUsage = Wire<typeof TopSharedResourceUsage>;

export const FileUsedInTarget = Schema.Struct({
  type: Str,
  id: nullable(Str),
  name: Str,
});
export type FileUsedInTarget = Wire<typeof FileUsedInTarget>;

export const TopSharedFileUsage = Schema.Struct({
  id: Str,
  filename: Str,
  contentType: Str,
  byteSize: Num,
  createdAt: nullable(Str),
  spaceId: nullable(Str),
  spaceName: nullable(Str),
  status: Str,
  usedIn: nullable(FileUsedInTarget),
});
export type TopSharedFileUsage = Wire<typeof TopSharedFileUsage>;

export const WorkspaceLimits = Schema.Struct({
  maxDbBytes: nullable(Num),
  maxFileBytes: nullable(Num),
  maxAppFileBytes: nullable(Num),
  maxUploadBytes: nullable(Num),
  maxPersonalSpaceDbBytes: nullable(Num),
  maxPersonalSpaceFileBytes: nullable(Num),
  maxHistoryWindowDays: nullable(Num),
  maxMembers: nullable(Num),
  maxApps: nullable(Num),
  maxAgents: nullable(Num),
  maxConcurrentActions: nullable(Num),
  appApiRpm: nullable(Num),
  mcpRpm: nullable(Num),
  uploadsRpm: nullable(Num),
  writesRpm: nullable(Num),
  triggerFiresRpm: nullable(Num),
});
export type WorkspaceLimits = Wire<typeof WorkspaceLimits>;

export const WorkspaceUsageBreakdown = Schema.Struct({
  workspaceId: Str,
  state: Schema.Literals(["active", "read_only", "suspended"]),
  canManage: Bool,
  reconciledAt: nullable(Str),
  dbBytes: Num,
  fileBytes: Num,
  limits: WorkspaceLimits,
  categories: nullable(WorkspaceUsageCategories),
  deletedSummary: nullable(DeletedStorageSummary),
  fileBreakdown: nullable(FileStorageBreakdown),
  sharedSpaces: Schema.Array(SharedSpaceUsage),
  personalSpaces: Schema.Array(PersonalSpaceUsage),
  topSharedResources: Schema.Array(TopSharedResourceUsage),
  topSharedFiles: Schema.Array(TopSharedFileUsage),
});
export type WorkspaceUsageBreakdown = Wire<typeof WorkspaceUsageBreakdown>;

/** A stored theme; see `Backend.Workspaces.Theme` and `theme.mjs`. */
export const StoredTheme = Schema.Union([
  Schema.Struct({ kind: Schema.Literal("system") }),
  Schema.Struct({ kind: Schema.Literal("custom"), background: Schema.String, accent: Schema.String, contrast: Num }),
]);
export type StoredTheme = Wire<typeof StoredTheme>;
/** The workspace's theme and the user's override; `null` follows the device or the workspace. */
export const ThemeSettings = Schema.Struct({ workspace: nullable(StoredTheme), user: nullable(StoredTheme) });
export type ThemeSettings = Wire<typeof ThemeSettings>;

/** The workspace's own colors, in order, archived ones included (`Backend.Workspaces.Palette`). */
export const WorkspaceColor = Schema.Struct({ id: Schema.String, name: Schema.String, color: Schema.String, archived: Schema.Boolean });
export type WorkspaceColor = Wire<typeof WorkspaceColor>;
export const WorkspaceColors = Schema.Struct({ colors: Schema.Array(WorkspaceColor) });
export type WorkspaceColors = Wire<typeof WorkspaceColors>;

// Page sync

/** Changed pages from `pages:catch_up` or `pages.changed` (`Backend.PageSync`). */
export const PageChanges = Schema.Struct({
  /** `access`: the user's capabilities on the page (an encoded mask). */
  pages: Schema.Array(Schema.Struct({ ...StoredBlock.fields, version: Num, access: opt(Str) })),
  removed: Schema.Array(Str),
});
export type PageChanges = Wire<typeof PageChanges>;

/** A part of `pages:catch_up` (`Backend.PageSync.catch_up/4`). */
export const CatchUpPart = Schema.Struct({ ...PageChanges.fields, cursor: Str, hasMore: Bool, reset: Bool });

/**
 * `page:load`: a page's content at a version. With `since`, the version of the content the
 * request had, only the blocks changed after it and those deleted (`removed`).
 */
export const PageLoadResponse = Schema.Struct({
  ...PageSyncResponse.fields,
  version: Num,
  since: opt(Num),
  removed: opt(Schema.Array(Str)),
});
export type PageLoadResponse = Wire<typeof PageLoadResponse>;

export const OfflineMergeResult = Schema.Struct({
  status: Schema.Literals(["merged", "branched", "recovered"]),
  branch: opt(Branch),
  reason: opt(Schema.String),
  pageId: opt(Schema.String),
  title: opt(Schema.String),
});

// Permissions

export const PermissionRole = Schema.Struct({
  id: Str,
  name: Str,
  description: nullable(Str),
  capabilities: Schema.Array(Str),
  seedKey: nullable(Str),
  delegable: opt(Bool),
});
export type PermissionRole = Wire<typeof PermissionRole>;

export const PermissionSpace = Schema.Struct({ id: Str, name: Str, kind: Schema.Literals(["personal", "shared"]), ownerUserId: nullable(Str) });
export type PermissionSpace = Wire<typeof PermissionSpace>;
export const PermissionGroup = Schema.Struct({ id: Str, name: Str, description: nullable(Str), memberIds: Schema.Array(Str) });
export type PermissionGroup = Wire<typeof PermissionGroup>;

export const PermissionPrincipal = Schema.Struct({ id: Str, name: nullable(Str), email: opt(nullable(Str)), status: opt(Str) });
export type PermissionPrincipal = Wire<typeof PermissionPrincipal>;

export const PermissionMember = Schema.Struct({
  ...PermissionPrincipal.fields,
  userId: Str,
  /** `agent`: an agent's user, which groups and shares take like anyone; not a member to manage. */
  accountType: Schema.Literals(["owner", "member", "guest", "agent", "app"]),
  status: Schema.Literals(["invited", "active", "suspended", "removed"]),
  personalContent: opt(Schema.Struct({ rootCount: Num })),
  authMethods: opt(Schema.Array(Schema.Literals(["password", "oidc"]))),
  blockId: opt(nullable(Str)),
  agentAccessMode: opt(nullable(Str)),
  agentConnected: opt(Bool),
  appNetworkMode: opt(nullable(Str)),
});
export type PermissionMember = Wire<typeof PermissionMember>;

export const PermissionBinding = Schema.Struct({
  id: Str,
  principalType: Schema.Literals(["user", "group", "workspace_members"]),
  principalId: Str,
  roleId: Str,
  roleName: nullable(Str),
  scopeType: Str,
  scopeId: Str,
  appliesToChildren: Bool,
  canRemove: opt(Bool),
});
export type PermissionBinding = Wire<typeof PermissionBinding>;

export const SpacePermissions = Schema.Struct({
  canManageSpace: Bool,
  canManageRoles: Bool,
  delegableRoleIds: Schema.Array(Str),
});
export type SpacePermissions = Wire<typeof SpacePermissions>;

export const WorkspacePermissionSettings = Schema.Struct({
  workspaceId: Str,
  capabilities: Schema.Array(Str),
  canManageRoles: Bool,
  canManageSpaces: Bool,
  canCreateSpaces: opt(Bool),
  manageableSpaceIds: opt(Schema.Array(Str)),
  spacePermissions: opt(Schema.Record(Str, SpacePermissions)),
  canManageGroups: Bool,
  canInviteMembers: Bool,
  canManageMembers: Bool,
  spaces: Schema.Array(PermissionSpace),
  roles: Schema.Array(PermissionRole),
  groups: Schema.Array(PermissionGroup),
  members: Schema.Array(PermissionMember),
  bindings: Schema.Array(PermissionBinding),
});
export type WorkspacePermissionSettings = Wire<typeof WorkspacePermissionSettings>;

/** The bindings an explanation names; without what managing them needs. */
const ExplanationBinding = Schema.Struct({
  id: Str,
  roleId: Str,
  roleName: nullable(Str),
  principalType: PermissionBinding.fields.principalType,
  principalId: Str,
  scopeType: Str,
  scopeId: Str,
});

export const AccessExplanation = Schema.Struct({
  allowed: Bool,
  capability: Str,
  effectiveCapabilities: Schema.Array(Str),
  bindings: Schema.Array(ExplanationBinding),
});
export type AccessExplanation = Wire<typeof AccessExplanation>;

export const InheritedAccessBinding = Schema.Struct({
  id: Str,
  principalType: PermissionBinding.fields.principalType,
  principalId: Str,
  principalName: Str,
  roleId: Str,
  roleName: nullable(Str),
  sourceType: Schema.Literals(["space", "ancestor"]),
  sourceId: Str,
  sourceName: Str,
});
export type InheritedAccessBinding = Wire<typeof InheritedAccessBinding>;

export const InheritedAccess = Schema.Struct({
  space: PermissionSpace,
  permissionMode: Schema.Literals(["inherit", "restricted"]),
  restrictedBy: nullable(Schema.Struct({ id: Str, title: Str, isSelf: Bool })),
  appBoundary: nullable(Schema.Struct({ id: Str, title: Str })),
  personalOwner: nullable(Schema.Struct({ id: Str, name: Str })),
  bindings: Schema.Array(InheritedAccessBinding),
});
export type InheritedAccess = Wire<typeof InheritedAccess>;

export const ResourceAccess = Schema.Struct({
  resource: StoredBlock,
  canManagePermissions: opt(Bool),
  spaces: Schema.Array(PermissionSpace),
  roles: Schema.Array(PermissionRole),
  groups: Schema.Array(PermissionPrincipal),
  members: Schema.Array(Schema.Struct({ ...PermissionPrincipal.fields, userId: Str, accountType: Str })),
  bindings: Schema.Array(PermissionBinding),
  inheritedAccess: opt(InheritedAccess),
  currentAccess: AccessExplanation,
});
export type ResourceAccess = Wire<typeof ResourceAccess>;

export const ResourceShare = Schema.Struct({
  resource: StoredBlock,
  canManagePermissions: opt(Bool),
  roles: Schema.Array(PermissionRole),
  groups: Schema.Array(Schema.Struct({ id: Str, name: Str })),
  members: Schema.Array(PersonCard),
  bindings: Schema.Array(PermissionBinding),
  inheritedAccess: opt(InheritedAccess),
});
export type ResourceShare = Wire<typeof ResourceShare>;

export const ResourceActions = Schema.Struct({ canShare: Bool, canManagePermissions: Bool });
export type ResourceActions = Wire<typeof ResourceActions>;

export interface TableFilterGroup {
  readonly operator: "and" | "or";
  readonly conditions: ReadonlyArray<TableFilterSchemaType>;
}
export interface TableCondition {
  readonly fieldId: string;
  readonly operator: string;
  readonly value?: unknown;
}
type TableFilterSchemaType = TableFilterGroup | TableCondition;

export const TableFilter: Schema.Codec<TableFilterSchemaType> = Schema.Union([
  Schema.Struct({
    operator: Schema.Literals(["and", "or"]),
    conditions: Schema.Array(Schema.suspend((): Schema.Codec<TableFilterSchemaType> => TableFilter)),
  }),
  Schema.Struct({ fieldId: Str, operator: Str, value: opt(Unknown) }),
]);
export type TableFilter =
  | { operator: "and" | "or"; conditions: TableFilter[] }
  | { fieldId: string; operator: string; value?: unknown };

/**
 * An index of a table (`Backend.Tables.RowIndexes.public_spec/1`): fields in order, each
 * ascending or descending. Rows that tie on every field are in the table's manual order.
 */
const IndexFields = Schema.Array(Schema.Struct({ fieldId: Str, direction: Schema.Literals(["asc", "desc"]) }));
export const IndexSpec = Schema.Struct({ fields: IndexFields, name: opt(Str) });
export type IndexSpec = Wire<typeof IndexSpec>;

/**
 * How fast a view is read (`Backend.Tables.RowIndexes.status/2`): `full`, an index covers
 * every condition and the order, so a page reads only its rows; `partial`, an index is used but
 * conditions are checked on each row, or the rows it finds are sorted after reading; `none`.
 */
export const ViewIndexStatus = Schema.Struct({
  level: Schema.Literals(["full", "partial", "none"]),
  /** The index used; `null` with `full` when the order alone serves it (no filter). */
  indexId: nullable(Str),
  /** The index that would make it `full`, if one would. */
  suggestion: nullable(IndexSpec),
  /** What is read without an index: conditions checked on each row, and the order all rows are sorted in. */
  unindexed: Schema.Struct({
    conditions: Schema.Array(TableFilter),
    orderBy: Schema.Array(Schema.Struct({ fieldId: Str, direction: Schema.Literals(["asc", "desc"]), nulls: Schema.Literals(["first", "last"]) })),
  }),
  /** Every index of the table, each field `used` by the view or not (a `building` index's once it is built). */
  indexes: Schema.Array(Schema.Struct({
    id: Str,
    used: Bool,
    building: Bool,
    fields: Schema.Array(Schema.Struct({ fieldId: Str, direction: Schema.Literals(["asc", "desc"]), used: Bool })),
  })),
});
export type ViewIndexStatus = Wire<typeof ViewIndexStatus>;

/** View metadata (`BackendWeb.ViewSettingsController`). */
export const ViewSettings = Schema.Struct({
  viewId: Str,
  tableId: Str,
  index: ViewIndexStatus,
});
export type ViewSettings = Wire<typeof ViewSettings>;

export const EffectiveAccess = Schema.Struct({ access: AccessSnapshot });

// Tables

const FieldOptionGroup = nullable(Schema.Literals(["to_do", "in_progress", "complete"]));

export const TableField = Schema.Struct({
  id: Str,
  tableId: Str,
  name: Str,
  type: TableFieldType,
  system: Bool,
  defaultVisible: Bool,
  config: Dict,
  /** Rollups only: stored, so views can sort and filter by it (`Backend.Tables.Rollups`). */
  stored: opt(Bool),
  rank: Str,
  alive: Bool,
  options: Schema.Array(Schema.Struct({ id: Str, name: Str, color: Str, rank: Str, group: FieldOptionGroup })),
});
export type TableField = Wire<typeof TableField>;

export const TableRow = Schema.Struct({ ...StoredBlock.fields, tableId: Str });
export type TableRow = Wire<typeof TableRow>;

export type { TableCellValue };

/**
 * A value the user entered into a cell someone else changed meanwhile (`Backend.Tables.CellConflicts`):
 * the cell keeps the other one. Without its names and `current` when the cell isn't visible anymore.
 */
export const CellConflict = Schema.Struct({
  id: Str,
  tableId: Str,
  rowId: Str,
  fieldId: Str,
  fieldType: Str,
  value: Schema.Unknown,
  createdAt: Str,
  available: Bool,
  current: Schema.optional(Schema.Unknown),
  fieldName: opt(Str),
  tableName: opt(nullable(Str)),
  rowTitle: opt(nullable(Str)),
  options: opt(Schema.Array(Schema.Struct({ id: Str, name: Str }))),
});
export type CellConflict = Wire<typeof CellConflict>;

export const TableOrder = Schema.Struct({
  fieldId: Str,
  direction: Schema.Literals(["asc", "desc"]),
  nulls: Schema.Literals(["first", "last"]),
});
export type TableOrder = Wire<typeof TableOrder>;

/**
 * A page of rows. A live page pinned to its range (`Backend.LiveQueries`) has `endCursor`, and
 * `splitCursor` once it grew past twice its limit: where to split it in two.
 */
export const TablePage = Schema.Struct({
  limit: Num,
  hasMore: Bool,
  nextCursor: nullable(Str),
  endCursor: opt(nullable(Str)),
  splitCursor: opt(nullable(Str)),
  openEnd: opt(Bool),
});
export type TablePage = Wire<typeof TablePage>;

export type TableQueryRequest = {
  viewId?: string;
  limit?: number;
  cursor?: string | null;
  rowIds?: string[];
  filter?: TableFilter | null;
  orderBy?: TableOrder[];
};

export const AvailableTable = Schema.Struct({ id: Str, name: Str });
export type AvailableTable = Wire<typeof AvailableTable>;

export const TableCatalog = Schema.Struct({ tables: Schema.Array(AvailableTable) });

/** What a table's editors manage besides rows (`BackendWeb.DatabaseController`). */
/** `building`: still being filled; no view uses it until it is built. */
export const TableIndex = Schema.Struct({ id: Str, name: opt(Str), fields: IndexFields, building: Bool });
export type TableIndex = Wire<typeof TableIndex>;
export const TableStructure = Schema.Struct({
  table: Schema.Struct({
    id: Str,
    name: Str,
    canManage: Bool,
    schemaOwnedByApp: opt(Bool),
    pagesEnabled: opt(Bool),
    rowPages: opt(Schema.Struct({ pageCount: Num, pagesWithContentCount: Num })),
    fields: Schema.Array(Schema.Struct({ id: Str, name: Str, type: Str })),
    indexes: Schema.Array(TableIndex),
  }),
  views: Schema.Array(Schema.Struct({ id: Str, name: Str, tableId: Str, index: ViewIndexStatus })),
});
export type TableStructure = Wire<typeof TableStructure>;

/** A view a database view block can show (`BackendWeb.ViewSettingsController.usable/2`). */
export const UsableView = Schema.Struct({ id: Str, name: Str, tableId: Str, tableName: Str });
export type UsableView = Wire<typeof UsableView>;
export const UsableViews = Schema.Struct({ views: Schema.Array(UsableView) });
/** Whether a database view block can show its view. */
export const ViewState = Schema.Struct({ state: Schema.Literals(["usable", "deleted", "no_access"]) });
export type ViewState = Wire<typeof ViewState>["state"];

export const TaskSourceField = Schema.Struct({
  id: Str,
  name: Str,
  type: Schema.Literals(["status", "person", "datetime", "relation"]),
  options: Schema.Array(Schema.Struct({ id: Str, name: Str, color: Str, group: FieldOptionGroup })),
});
export type TaskSourceField = Wire<typeof TaskSourceField>;

export const TaskSource = Schema.Struct({
  id: Str,
  membershipId: nullable(Str),
  tableId: Str,
  tableName: Str,
  titleFieldId: opt(nullable(Str)),
  statusField: TaskSourceField,
  assigneeField: TaskSourceField,
  dueDateField: nullable(TaskSourceField),
  parentField: opt(nullable(TaskSourceField)),
  subtasksFieldId: opt(nullable(Str)),
});
export type TaskSource = Wire<typeof TaskSource>;

const Person = Schema.Struct({
  id: Str,
  name: Str,
  avatar: opt(nullable(Str)),
  agent: opt(Bool),
  app: opt(Bool),
});

export const TableMetadataResponse = Schema.Struct({
  access: opt(AccessSnapshot),
  tableId: Str,
  viewId: nullable(Str),
  syncedAt: Str,
  schemaOwnedByApp: opt(Bool),
  pagesEnabled: opt(Bool),
  fields: Schema.Array(TableField),
  taskSource: nullable(TaskSource),
  viewQuery: Schema.Struct({
    filter: Schema.Union([TableFilter, Schema.Struct({})]),
    orderBy: Schema.Array(TableOrder),
    securityFilter: opt(nullable(TableFilter)),
  }),
});
export type TableMetadataResponse = Omit<Wire<typeof TableMetadataResponse>, "viewQuery"> & {
  viewQuery: { filter: TableFilter | Record<string, never>; orderBy: TableOrder[]; securityFilter?: TableFilter | null };
};

export const TableRowsResponse = Schema.Struct({
  access: opt(AccessSnapshot),
  tableId: Str,
  viewId: nullable(Str),
  syncedAt: Str,
  actors: Schema.Array(Person),
  people: Schema.Array(Schema.Struct({ ...Person.fields, active: Bool })),
  rows: Schema.Array(TableRow),
  values: Schema.Array(TableCellValue),
  page: TablePage,
  query: Schema.Struct({ filter: nullable(TableFilter), orderBy: Schema.Array(TableOrder) }),
  /** The fields the rows are read with (live queries: of the same moment). */
  fields: opt(Schema.Array(TableField)),
});
export type TableRowsResponse = Omit<Wire<typeof TableRowsResponse>, "query"> & {
  query: { filter: TableFilter | null; orderBy: TableOrder[] };
};

export const TableGroupBucket = Schema.Struct({
  key: Str,
  label: Str,
  color: Str,
  statusGroup: nullable(FieldOptionGroup),
  cellValue: Schema.Unknown,
  isEmptyGroup: Bool,
  filter: nullable(TableFilter),
  totalCount: Num,
  rows: Schema.Array(TableRow),
  page: TablePage,
});
export type TableGroupBucket = Omit<Wire<typeof TableGroupBucket>, "filter"> & {
  filter: TableFilter | null;
};

export const TableGroupsResponse = Schema.Struct({
  access: opt(AccessSnapshot),
  tableId: Str,
  viewId: nullable(Str),
  syncedAt: Str,
  groupByFieldId: Str,
  groups: Schema.Array(TableGroupBucket),
  actors: Schema.Array(Person),
  people: Schema.Array(Schema.Struct({ ...Person.fields, active: Bool })),
  values: Schema.Array(TableCellValue),
  query: Schema.Struct({ filter: nullable(TableFilter), orderBy: Schema.Array(TableOrder) }),
  fields: opt(Schema.Array(TableField)),
});
export type TableGroupsResponse = Omit<Wire<typeof TableGroupsResponse>, "query" | "groups"> & {
  groups: TableGroupBucket[];
  query: { filter: TableFilter | null; orderBy: TableOrder[] };
};

export type TableGroupsRequest = {
  viewId?: string;
  groupByFieldId: string;
  filter?: TableFilter | null;
  orderBy?: TableOrder[];
  hideEmptyGroups?: boolean;
  groupOrder?: string[];
  perGroupLimit?: number;
};

export type TableSyncResponse = TableMetadataResponse & TableRowsResponse & {
  availableTables: AvailableTable[];
  /** Rows from the table's copy on this device: `rows` are the window at `offset` of `total`. */
  local?: { total: number; offset: number };
};

/** A table row's properties (`Backend.Tables.serialize_row_properties/3`): the table's fields and the row's values. */
export const RowPropertiesResponse = Schema.Struct({
  access: opt(AccessSnapshot),
  rowProperties: nullable(
    Schema.Struct({
      tableId: Str,
      viewId: nullable(Str),
      syncedAt: Str,
      actors: TableRowsResponse.fields.actors,
      people: TableRowsResponse.fields.people,
      fields: Schema.Array(TableField),
      taskSource: opt(nullable(TaskSource)),
      rows: Schema.Array(TableRow),
      values: Schema.Array(TableCellValue),
    }),
  ),
});

// Tasks

export type TaskFilter = "all" | "assigned_to_me" | "unassigned" | "overdue" | "completed";

export const TaskViewLayout = Schema.Literals(["list", "board"]);
export type TaskViewLayout = typeof TaskViewLayout.Type;

export const TaskViewConfig = Schema.Struct({
  sourceIds: nullable(Schema.Array(Str)),
  assignee: Schema.Literals(["any", "me", "unassigned", "specific"]),
  assigneeIds: Schema.Array(Str),
  statusGroups: Schema.Array(FieldOptionGroup),
  due: Schema.Literals(["any", "overdue", "today", "next_7_days", "has_due", "no_due"]),
  subtasks: Schema.Literals(["nested", "flat", "top_level_only"]),
  groupBy: Schema.Literals(["none", "status_group", "source", "due_bucket", "assignee"]),
  sortBy: Schema.Literals(["updated_at", "due_date", "title", "status"]),
  sortDir: Schema.Literals(["asc", "desc"]),
});
export type TaskViewConfig = Wire<typeof TaskViewConfig>;

export const TaskView = Schema.Struct({
  id: Str,
  name: Str,
  icon: nullable(Str),
  position: Num,
  layout: TaskViewLayout,
  config: TaskViewConfig,
});
export type TaskView = Wire<typeof TaskView>;

export const TaskViewResponse = Schema.Struct({
  view: TaskView,
});

export const TaskViewsReorderResponse = Schema.Struct({
  views: Schema.Array(TaskView),
});

export const TaskItem = Schema.Struct({
  id: Str,
  title: Str,
  tableId: Str,
  taskSourceId: Str,
  status: Schema.Struct({ id: Str, name: Str, color: Str, group: Schema.Literals(["to_do", "in_progress", "complete"]) }),
  assignees: Schema.Array(Person),
  dueDate: nullable(Num),
  parentId: opt(nullable(Str)),
  parentTitle: opt(nullable(Str)),
  subtaskCount: opt(Num),
  completedSubtaskCount: opt(Num),
  directSubtaskCount: opt(Num),
  updatedAt: Str,
});
export type TaskItem = Wire<typeof TaskItem>;

export const TaskAncestor = Schema.Struct({
  id: Str,
  title: Str,
});
export type TaskAncestor = Wire<typeof TaskAncestor>;

export const TaskSubtasksResponse = Schema.Struct({
  taskId: Str,
  tableId: Str,
  taskSource: TaskSource,
  ancestors: Schema.Array(TaskAncestor),
  subtasks: Schema.Array(TaskItem),
  progress: Schema.Struct({ total: Num, completed: Num }),
});
export type TaskSubtasksResponse = Wire<typeof TaskSubtasksResponse>;

export const TasksResponse = Schema.Struct({
  access: AccessSnapshot,
  views: Schema.Array(TaskView),
  activeViewId: nullable(Str),
  sources: Schema.Array(TaskSource),
  availableSources: Schema.Array(TaskSource),
  members: Schema.Array(Person),
  tasks: Schema.Array(TaskItem),
  nextCursor: nullable(Str),
});
export type TasksResponse = Wire<typeof TasksResponse>;

export type TaskSourceSettings = {
  tableId: string;
  tableName: string;
  source: TaskSource | null;
  fields: TaskSourceField[];
};

// Files

export const FileAsset = Schema.Struct({
  id: Str,
  workspaceId: Str,
  filename: Str,
  contentType: Str,
  byteSize: Num,
  checksum: Str,
  status: Schema.Literals(["pending", "ready"]),
  inlineSafe: opt(Bool),
  url: Str,
  createdAt: Str,
});
export type FileAsset = Wire<typeof FileAsset>;

export const FileDownloadInfo = Schema.Struct({
  ...FileAsset.fields,
  expiresAt: Str,
});
export type FileDownloadInfo = Wire<typeof FileDownloadInfo>;

export const FileUploadInstruction = Schema.Struct({
  mode: Schema.Literals(["s3", "local"]),
  method: Schema.Literal("PUT"),
  url: Str,
  headers: Schema.Record(Str, Str),
  expiresAt: Str,
  uploadToken: Str,
});
export type FileUploadInstruction = Wire<typeof FileUploadInstruction>;

/** A workspace's own emoji: an uploaded image, typed as `:name:`. */
export const CustomEmoji = Schema.Struct({ id: Str, name: Str, fileAssetId: Str, createdBy: nullable(Str) });
export type CustomEmoji = Wire<typeof CustomEmoji>;
export const CustomEmojiList = Schema.Struct({ emojis: Schema.Array(CustomEmoji), canAdd: Bool });
export type CustomEmojiList = Wire<typeof CustomEmojiList>;

// Realtime

/** A block text change pushed with its event; `null` when too large to push (sync instead). */
export const RemoteTextUpdate = Schema.Struct({ blockId: Str, update: Str });
export type RemoteTextUpdate = Wire<typeof RemoteTextUpdate>;

export const BlocksChangedEvent = Schema.Struct({
  type: Schema.Literal("blocks_changed"),
  workspaceId: Str,
  pageId: Str,
  blockIds: Schema.Array(Str),
  changedAt: Str,
  actorId: Str,
  clientTransactionId: opt(nullable(Str)),
  textOnly: Bool,
  textUpdates: nullable(Schema.Array(RemoteTextUpdate)),
});
export type BlocksChangedEvent = Wire<typeof BlocksChangedEvent>;

export const TableChangedEvent = Schema.Struct({
  type: Schema.Literal("table_changed"),
  workspaceId: Str,
  pageId: Str,
  tableId: Str,
  rowIds: opt(Schema.Array(Str)),
  changedAt: Str,
  actorId: Str,
  clientTransactionId: opt(nullable(Str)),
});
export type TableChangedEvent = Wire<typeof TableChangedEvent>;

export const MessageMention = Schema.Struct({ userId: Str, start: Num, length: Num, name: Str, avatar: opt(nullable(Str)) });
export type MessageMention = Wire<typeof MessageMention>;

/** One emoji on a message: a Unicode emoji or a custom emoji's id, and who added it, first first. */
export const MessageReaction = Schema.Struct({
  emoji: nullable(Str),
  customEmojiId: nullable(Str),
  count: Num,
  userIds: Schema.Array(Str),
  userNames: Schema.Array(Str),
});
export type MessageReaction = Wire<typeof MessageReaction>;

export const MessageBodyFormat = Schema.Literals(["plain", "markdown"]);
export type MessageBodyFormat = typeof MessageBodyFormat.Type;

export const AppEmbedAttachment = Schema.Struct({
  type: Schema.Literal("app_embed"),
  appId: Str,
  entry: opt(Str),
  props: opt(Dict),
  height: opt(nullable(Num)),
});
export type AppEmbedAttachment = Wire<typeof AppEmbedAttachment>;

export const HtmlAttachment = Schema.Struct({
  type: Schema.Literal("html"),
  html: Str,
  title: opt(nullable(Str)),
  height: opt(nullable(Num)),
});
export type HtmlAttachment = Wire<typeof HtmlAttachment>;

export const MessageAttachment = Schema.Union([AppEmbedAttachment, HtmlAttachment]);
export type MessageAttachment = Wire<typeof MessageAttachment>;

export const ConversationMessage = Schema.Struct({
  id: Str,
  conversationId: Str,
  workspaceId: Str,
  authorId: Str,
  author: opt(nullable(Person)),
  body: Str,
  bodyFormat: Str,
  mentions: Schema.Array(MessageMention),
  attachments: opt(Schema.Array(MessageAttachment)),
  reactions: opt(Schema.Array(MessageReaction)),
  editedAt: opt(nullable(Str)),
  deletedAt: opt(nullable(Str)),
  threadId: opt(nullable(Str)),
  threadReplyCount: opt(Num),
  threadUnreadCount: opt(Num),
  threadLastReadAt: opt(nullable(Str)),
  insertedAt: opt(Str),
  updatedAt: opt(Str),
});
export type ConversationMessage = Wire<typeof ConversationMessage>;

export const ConversationMessagePage = Schema.Struct({
  messages: Schema.Array(ConversationMessage),
  hasOlder: Bool,
  hasNewer: Bool,
});
export type ConversationMessagePage = Wire<typeof ConversationMessagePage>;

export const ConversationReadState = Schema.Struct({
  lastReadMessageId: opt(nullable(Str)),
  lastReadAt: opt(nullable(Str)),
  firstUnreadMessageId: opt(nullable(Str)),
  unreadCount: Num,
});
export type ConversationReadState = Wire<typeof ConversationReadState>;

export const ConversationSummary = Schema.Struct({
  id: Str,
  workspaceId: Str,
  spaceId: Str,
  permissionMode: Schema.Literals(["inherit", "restricted"]),
  kind: Str,
  parentType: Str,
  parentId: Str,
  parentConversationId: opt(nullable(Str)),
  parentMessageId: opt(nullable(Str)),
});
export type ConversationSummary = Wire<typeof ConversationSummary>;

export const ConversationJoinResponse = Schema.Struct({
  conversation: Schema.Struct({ id: Str }),
  messagePage: ConversationMessagePage,
  readState: ConversationReadState,
  /** Workspace events numbered up to this are in the snapshot; later ones come live. */
  eventCursor: Num,
});
export type ConversationJoinResponse = Wire<typeof ConversationJoinResponse>;

export const ThreadSummary = Schema.Struct({ threadId: Str, parentMessageId: Str, parentConversationId: Str, replyCount: Num });
export type ThreadSummary = Wire<typeof ThreadSummary>;

export const WorkspaceEvent = Schema.Struct({
  id: Str,
  workspaceId: Str,
  /** Given once the event is delivered; `null` in the answer to the request that made it. */
  sequence: nullable(Num),
  type: Str,
  schemaVersion: Num,
  actorId: opt(nullable(Str)),
  subjectType: opt(nullable(Str)),
  subjectId: opt(nullable(Str)),
  correlationId: opt(nullable(Str)),
  causationId: opt(nullable(Str)),
  data: Schema.Struct({
    message: opt(nullable(ConversationMessage)),
    conversation: opt(nullable(ConversationSummary)),
    thread: opt(nullable(ThreadSummary)),
    conversationId: opt(Str),
    messageId: opt(Str),
    reactions: opt(Schema.Array(MessageReaction)),
    userId: opt(Str),
    lastReadMessageId: opt(Str),
    lastReadAt: opt(Str),
  }),
  occurredAt: Str,
});
export type WorkspaceEvent = Wire<typeof WorkspaceEvent>;

// Agents (`Backend.Agents`)

export const AgentAccessMode = Schema.Literals(["shared", "owner_read", "owner_suggest", "owner_edit"]);
export type AgentAccessMode = typeof AgentAccessMode.Type;

export const Agent = Schema.Struct({
  id: Str,
  /** Its page: the agent's name is its title, and access to it decides who uses the agent. */
  blockId: Str,
  name: Str,
  description: Str,
  instructions: opt(Str),
  accessMode: opt(AgentAccessMode),
  ownerId: opt(nullable(Str)),
  ownerName: opt(nullable(Str)),
  /** A program acting as the agent has its socket open (`BackendWeb.AgentChannel`). */
  online: Bool,
  hasConnections: opt(Bool),
  running: Num,
  /** In the list only: whether the user may connect programs as it (manages its page). */
  canManage: opt(Bool),
});
export type Agent = Wire<typeof Agent>;

/** A program connected as an agent through OAuth (`Backend.Agents.Grant`). */
export const AgentConnection = Schema.Struct({
  id: Str,
  clientName: Str,
  grantedBy: nullable(Schema.Struct({ id: Str, name: Str })),
  lastUsedAt: nullable(Str),
  insertedAt: Str,
});
export type AgentConnection = Wire<typeof AgentConnection>;

/** What an agent reaches on its own: a page, table, app, space or the workspace shared with it. */
export const AgentAccess = Schema.Struct({
  bindingId: opt(nullable(Str)),
  type: Schema.Literals(["page", "table", "app", "space", "workspace"]),
  id: Str,
  title: Str,
  role: Str,
  roleId: opt(Str),
  direct: opt(Bool),
  viaGroup: opt(nullable(Str)),
  canRevoke: opt(Bool),
});
export type AgentAccess = Wire<typeof AgentAccess>;

export const AgentGroupMembership = Schema.Struct({
  id: Str,
  name: Str,
  canRemove: Bool,
});
export type AgentGroupMembership = Wire<typeof AgentGroupMembership>;

export const AgentAccessSummary = Schema.Struct({
  access: Schema.Array(AgentAccess),
  groups: Schema.Array(AgentGroupMembership),
  accessMode: AgentAccessMode,
  ownerId: nullable(Str),
  ownerName: opt(nullable(Str)),
  inPersonalSpace: opt(Bool),
});
export type AgentAccessSummary = Wire<typeof AgentAccessSummary>;

export const AgentTriggerKind = Schema.Literals(["table_row_created", "table_row_updated"]);
export type AgentTriggerKind = typeof AgentTriggerKind.Type;

export const AgentTrigger = Schema.Struct({
  id: Str,
  agentId: Str,
  kind: AgentTriggerKind,
  tableId: Str,
  tableName: Str,
  fieldId: nullable(Str),
  fieldName: nullable(Str),
  matchValue: nullable(Str),
  promptTemplate: Str,
  enabled: Bool,
  ignoreAgents: opt(Bool),
  insertedAt: Str,
});
export type AgentTrigger = Wire<typeof AgentTrigger>;

/** A program asking to act as an agent, for the authorization page. */
export const OAuthClientInfo = Schema.Struct({ id: Str, name: Str });
export type OAuthClientInfo = Wire<typeof OAuthClientInfo>;

/** `pending` until the agent takes the first message, also while it is offline. */
export const AgentSessionState = Schema.Literals(["pending", "running", "waiting", "idle", "failed"]);
export type AgentSessionState = typeof AgentSessionState.Type;

/**
 * One item of a session (`Backend.Agents.Activity`): `user_message`, `assistant_message`,
 * `thought`, `tool_call`, `plan`, `approval` or `error`; `data` depends on `kind`.
 */
export const AgentActivity = Schema.Struct({
  id: Str,
  position: Num,
  turn: Num,
  kind: Str,
  status: Str,
  data: Dict,
  insertedAt: Str,
  updatedAt: Str,
});
export type AgentActivity = Wire<typeof AgentActivity>;

export const AgentSession = Schema.Struct({
  id: Str,
  agentId: Str,
  agentName: nullable(Str),
  startedBy: nullable(Schema.Struct({ id: Str, name: Str })),
  /** Someone marked it finished; a message reopens it. */
  finishedAt: nullable(Str),
  finishedBy: nullable(Schema.Struct({ id: Str, name: Str })),
  /** Whom the agent works for this turn: only they answer its approvals. */
  turnBy: nullable(Schema.Struct({ id: Str, name: Str })),
  pageId: nullable(Str),
  pageTitle: nullable(Str),
  /** The blocks of the page the person pointed at when starting it. */
  blockIds: Schema.Array(Str),
  /** On a page: `suggest` changes a branch of it (`branch`) that people review, `direct` the page. */
  mode: Schema.Literals(["suggest", "direct"]),
  branch: nullable(Branch),
  /** The agent changed the branch: there is something to review. */
  suggested: Schema.Boolean,
  /** `team`: everyone who can see the agent works in it; `private`: the owner and its shares. */
  visibility: Schema.Literals(["team", "private"]),
  title: Str,
  state: AgentSessionState,
  lastMessage: nullable(Str),
  approval: nullable(AgentActivity),
  /** Messages from people who may only interact, waiting for the owner (who started it). */
  heldMessages: Num,
  insertedAt: Str,
  updatedAt: Str,
});
export type AgentSession = Wire<typeof AgentSession>;

/**
 * What the user may do with a session: `owner` everything and sharing it, `full` send messages,
 * answer approvals, stop and move it, `interact` send messages the owner approves, `view` read it.
 */
export const AgentSessionAccess = Schema.Literals(["owner", "full", "interact", "view"]);
export type AgentSessionAccess = typeof AgentSessionAccess.Type;

/** Whom a session is shared with (`Backend.Agents.SessionShare`), and for its owner whom it can be. */
export const AgentSessionShares = Schema.Struct({
  shares: Schema.Array(Schema.Struct({
    id: Str,
    principalType: Schema.Literals(["user", "group"]),
    principalId: Str,
    name: nullable(Str),
    level: Schema.Literals(["view", "interact", "full"]),
  })),
  canShare: Bool,
  members: Schema.Array(Schema.Struct({ id: Str, name: Str })),
  groups: Schema.Array(Schema.Struct({ id: Str, name: Str })),
});
export type AgentSessionShares = Wire<typeof AgentSessionShares>;

/**
 * A session with everything it did, and what the user may do with it: `GET
 * /api/agent-sessions/:id`. Messages the agent hasn't taken yet are `user_message`s still
 * `pending`: the queue; `held` ones wait for the owner.
 */
export const AgentSessionDetail = Schema.Struct({
  session: AgentSession,
  activities: Schema.Array(AgentActivity),
  access: AgentSessionAccess,
});
export type AgentSessionDetail = Wire<typeof AgentSessionDetail>;

/** Joining an open session's channel: the activities streaming now, as they are so far. */
export const AgentSessionLive = Schema.Struct({
  activities: Schema.Array(AgentActivity),
});
export type AgentSessionLive = Wire<typeof AgentSessionLive>;

/**
 * An event on the workspace channel (`Backend.WorkspaceDelivery`). `data` depends on `type`:
 * `pages.changed` carries `PageChanges`, `tables.changed` the table ids.
 */
export const WorkspaceDeliveryEnvelope = Schema.Struct({
  sessionId: Str,
  sequence: Num,
  workspaceSequence: Num,
  type: Str,
  /** `null` for what the delivery itself sends (`pages.changed`, `tables.changed`). */
  eventId: nullable(Str),
  data: Schema.Struct({
    event: opt(WorkspaceEvent),
    subjectType: opt(nullable(Str)),
    subjectId: opt(nullable(Str)),
    /** The user's own sidebar sections changed (on another device, too). */
    sectionsChanged: opt(Bool),
    pageIds: opt(Schema.Array(Str)),
    actorId: opt(nullable(Str)),
    clientTransactionId: opt(nullable(Str)),
    textOnly: opt(Bool),
    textUpdates: opt(nullable(Schema.Array(RemoteTextUpdate))),
    // `pages.changed`
    pages: opt(PageChanges.fields.pages),
    removed: opt(Schema.Array(Str)),
    // `tables.changed`
    tableIds: opt(Schema.Array(Str)),
    // `agent_session.updated`; `sharingChanged` when whom it's shared with changed
    session: opt(AgentSession),
    sharingChanged: opt(Bool),
    // `agent_activity.updated`
    sessionId: opt(Str),
    activity: opt(AgentActivity),
    // `agent.updated`
    agent: opt(Agent),
    // `notification.created` / `notification.updated` / `notification.read_all`
    recipientId: opt(Str),
    notification: opt(Schema.Unknown),
    unreadCount: opt(Num),
    readAt: opt(Str),
    markedCount: opt(Num),
  }),
});
export type WorkspaceDeliveryEnvelope = Wire<typeof WorkspaceDeliveryEnvelope>;

export const WorkspaceJoinResponse = Schema.Struct({
  sessionId: Str,
  sequence: Num,
  resyncRequired: Bool,
  /** Unread messages per channel, counting workspace events up to `unreadThrough`. */
  unreadByConversation: Schema.Record(Str, Num),
  lastReadAtByConversation: Schema.Record(Str, Str),
  unreadThrough: Num,
  unreadNotificationsCount: opt(Num),
});

/** Another tab on the same page, and where its cursor is (base64 Loro cursors in `blockId`'s text). */
export type PagePeer = {
  presenceId: string;
  userId: string;
  name: string;
  blockId: string | null;
  anchor: string | null;
  head: string | null;
};

export type PeerCursor = { blockId: string; anchor: string | null; head: string | null };

/** Another tab's cursor moved; `blockId` is `null` when it stopped editing. */
export const CursorEvent = Schema.Struct({
  presenceId: Str,
  blockId: nullable(Str),
  anchor: nullable(Str),
  head: nullable(Str),
});

export const TrashSettings = Schema.Struct({
  retentionDays: nullable(Num),
  defaultRetentionDays: Num,
  minRetentionDays: Num,
  maxRetentionDays: Num,
});
export type TrashSettings = Wire<typeof TrashSettings>;

export const TrashActor = Schema.Struct({
  id: Str,
  name: Str,
  email: Str,
});

export const NotificationKind = Schema.Literals([
  "message_mention",
  "thread_reply",
  "page_mention",
  "task_assigned",
  "date_reminder",
  "offline_conflict",
  "resource_shared",
  "agent_session",
]);
export type NotificationKind = Wire<typeof NotificationKind>;

export const NotificationActor = Schema.Struct({
  id: Str,
  name: Str,
  email: Str,
});

export const NotificationItem = Schema.Struct({
  id: Str,
  kind: NotificationKind,
  resourceType: Str,
  resourceId: Str,
  targetUrl: Str,
  title: Str,
  body: Str,
  metadata: Schema.Record(Str, Schema.Unknown),
  actor: nullable(NotificationActor),
  readAt: nullable(Str),
  archivedAt: nullable(Str),
  snoozedUntil: nullable(Str),
  pushedAt: nullable(Str),
  insertedAt: nullable(Str),
});
export type NotificationItem = Wire<typeof NotificationItem>;

export const NotificationChannelPref = Schema.Struct({
  inbox: Bool,
  push: Bool,
});
export type NotificationChannelPref = Wire<typeof NotificationChannelPref>;

export const NotificationPreferences = Schema.Struct({
  pushMode: Schema.Literals(["smart", "always", "off"]),
  quietHoursEnabled: Bool,
  quietHoursStart: Str,
  quietHoursEnd: Str,
  timezone: Str,
  channels: Schema.Record(Str, NotificationChannelPref),
});
export type NotificationPreferences = Wire<typeof NotificationPreferences>;

export const PushSubscriptionItem = Schema.Struct({
  id: Str,
  deviceId: Str,
  deviceLabel: Str,
  platform: Schema.Literals(["web", "ios", "android"]),
  lastSeenAt: nullable(Str),
  lastError: nullable(Str),
  insertedAt: nullable(Str),
});
export type PushSubscriptionItem = Wire<typeof PushSubscriptionItem>;

export const DateReminderItem = Schema.Struct({
  id: Str,
  tableId: Str,
  rowId: Str,
  fieldId: Str,
  targetAt: Str,
  offsetMinutes: Num,
  fireAt: Str,
  firedAt: nullable(Str),
});
export type DateReminderItem = Wire<typeof DateReminderItem>;

export const NotificationsListResponse = Schema.Struct({
  notifications: Schema.Array(NotificationItem),
  unreadCount: Num,
});
export type NotificationsListResponse = Wire<typeof NotificationsListResponse>;

export const NotificationMutationResponse = Schema.Struct({
  notification: NotificationItem,
  unreadCount: Num,
});
export type NotificationMutationResponse = Wire<typeof NotificationMutationResponse>;

export const NotificationReadAllResponse = Schema.Struct({
  markedCount: Num,
  unreadCount: Num,
});
export type NotificationReadAllResponse = Wire<typeof NotificationReadAllResponse>;

export const NotificationUnreadCountResponse = Schema.Struct({
  unreadCount: Num,
});

export const NotificationPreferencesResponse = Schema.Struct({
  preferences: NotificationPreferences,
});

export const VapidPublicKeyResponse = Schema.Struct({
  publicKey: Str,
});

export const PushSubscriptionsResponse = Schema.Struct({
  subscriptions: Schema.Array(PushSubscriptionItem),
});

export const PushSubscriptionResponse = Schema.Struct({
  subscription: PushSubscriptionItem,
});

export const DateRemindersResponse = Schema.Struct({
  reminders: Schema.Array(DateReminderItem),
});

export const DateReminderResponse = Schema.Struct({
  reminder: DateReminderItem,
});

export const TrashItem = Schema.Struct({
  kind: Schema.Literals(["block", "row"]),
  id: Str,
  blockType: Str,
  title: Str,
  icon: nullable(Str),
  spaceName: nullable(Str),
  isPersonal: Bool,
  parentId: nullable(Str),
  parentTitle: nullable(Str),
  tableId: nullable(Str),
  tableTitle: nullable(Str),
  deletedAt: nullable(Str),
  deletedBy: nullable(TrashActor),
  expiresAt: nullable(Str),
  canRestore: Bool,
  canDelete: Bool,
});
export type TrashItem = Wire<typeof TrashItem>;

export const TrashListResponse = Schema.Struct({
  items: Schema.Array(TrashItem),
  settings: TrashSettings,
  canManageWorkspace: Bool,
});
export type TrashListResponse = Wire<typeof TrashListResponse>;

export const TrashRestoreResponse = Schema.Struct({
  status: Str,
  restored: Schema.Struct({
    kind: Schema.Literals(["block", "row"]),
    id: Str,
    blockType: opt(Str),
    parentId: opt(nullable(Str)),
    tableId: opt(Str),
  }),
});
export type TrashRestoreResponse = Wire<typeof TrashRestoreResponse>;
