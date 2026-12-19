import type { Readable } from "node:stream";

export type TgAuthState =
  | "unconfigured"
  | "connecting"
  | "logged_out"
  | "qr_waiting"
  | "qr_scanned"
  | "code_sent"
  | "password_required"
  | "ready"
  | "error";

export interface TgUserSummary {
  id: number;
  firstName: string;
  lastName: string | null;
  username: string | null;
  phone: string | null;
  isPremium: boolean;
  avatarUrl: string | null;
}

export interface TgStatus {
  enabled: boolean;
  state: TgAuthState;
  hasCredentials: boolean;
  apiId: number | null;
  qrUrl: string | null;
  qrExpiresAt: number | null;
  phoneHint: string | null;
  passwordHint: string | null;
  user: TgUserSummary | null;
  downloadPoolSize: number;
  cacheBytesUsed: number;
  cacheQuotaBytes: number;
  activeStreams: number;
  ffmpegAvailable: boolean;
  lastError: string | null;
}

export interface TgFolder {
  id: number;
  title: string;
  emoticon: string | null;
  unreadCount: number;
}

export type TgPeerKind = "user" | "bot" | "group" | "supergroup" | "channel";

export type TgMediaKind =
  | "photo"
  | "video"
  | "document"
  | "sticker"
  | "animation"
  | "voice"
  | "audio"
  | "webpage"
  | "poll"
  | "unsupported";

export interface TgWebPageInfo {
  url: string;
  displayUrl: string | null;
  siteName: string | null;
  title: string | null;
  description: string | null;
}

export interface TgPollOptionInfo {
  index: number;
  text: string;
  voters: number;
  chosen: boolean;
}

export interface TgPollInfo {
  question: string;
  totalVoters: number;
  isClosed: boolean;
  isQuiz: boolean;
  options: TgPollOptionInfo[];
}

export interface TgMediaInfo {
  kind: TgMediaKind;
  isPlayableVideo: boolean;
  needsRemux: boolean;
  isHevc: boolean;
  isRoundVideo: boolean;
  hasSpoiler: boolean;
  fileName: string | null;
  mimeType: string | null;
  fileSize: number | null;
  width: number | null;
  height: number | null;
  duration: number | null;
  dcId: number | null;
  stickerEmoji: string | null;
  isAnimatedSticker: boolean;
  thumbUrl: string | null;
  mediaUrl: string | null;
  streamUrl: string | null;
  remuxUrl: string | null;
  storyboardUrl: string | null;
  webpage: TgWebPageInfo | null;
  poll: TgPollInfo | null;
}

export interface TgTextEntity {
  offset: number;
  length: number;
  kind:
    | "bold"
    | "italic"
    | "code"
    | "pre"
    | "underline"
    | "strikethrough"
    | "spoiler"
    | "url"
    | "text_url"
    | "mention"
    | "hashtag"
    | "bot_command"
    | "blockquote";
  url?: string;
  language?: string;
}

export interface TgInlineButton {
  text: string;
  kind: "callback" | "url" | "webview" | "switch_inline" | "other";
  url?: string;
  callbackDataBase64?: string;
}

export interface TgReactionCount {
  emoji: string;
  count: number;
  chosen: boolean;
}

export interface TgReplyHeader {
  replyToMsgId: number;
  replyToTopId: number | null;
  senderName: string | null;
  previewText: string | null;
  quoteText: string | null;
  hasMedia: boolean;
}

export interface TgMessageSummary {
  id: number;
  chatId: number;
  topicId: number | null;
  groupedId: string | null;
  isOutgoing: boolean;
  isChannelPost: boolean;
  isService: boolean;
  serviceText: string | null;
  isPinned: boolean;
  isEdited: boolean;
  isContentProtected: boolean;
  date: number;
  views: number | null;
  forwards: number | null;
  senderId: number | null;
  senderName: string;
  senderRank: string | null;
  senderAvatarUrl: string | null;
  forwardFromName: string | null;
  text: string;
  entities: TgTextEntity[];
  replyTo: TgReplyHeader | null;
  media: TgMediaInfo | null;
  inlineButtons: TgInlineButton[][];
  reactions: TgReactionCount[];
  commentsCount: number | null;
  canGetComments: boolean;
}

export interface TgDialogSummary {
  chatId: number;
  peerType: TgPeerKind;
  title: string;
  username: string | null;
  avatarUrl: string | null;
  isSelf: boolean;
  isPinned: boolean;
  isMuted: boolean;
  isArchived: boolean;
  isForum: boolean;
  isVerified: boolean;
  memberCount: number | null;
  unreadCount: number;
  unreadMentionsCount: number;
  lastReadIngoingId: number;
  lastReadOutgoingId: number;
  draftText: string | null;
  folderIds: number[];
  lastMessage: TgMessageSummary | null;
  updatedAt: number;
}

export interface TgForumTopic {
  id: number;
  chatId: number;
  title: string;
  iconColor: number;
  iconEmoji: string | null;
  unreadCount: number;
  isPinned: boolean;
  isClosed: boolean;
  isGeneral: boolean;
  lastMessage: TgMessageSummary | null;
}

export interface TgDialogsResponse {
  status: TgStatus;
  folders: TgFolder[];
  dialogs: TgDialogSummary[];
}

export interface TgHistoryResponse {
  chatId: number;
  dialog: TgDialogSummary | null;
  messages: TgMessageSummary[];
  hasMore: boolean;
}

export interface TgDiscussionResponse {
  discussionChatId: number;
  rootMessageId: number;
  rootMessage: TgMessageSummary | null;
  comments: TgMessageSummary[];
  hasMore: boolean;
}

export interface TgStreamDescriptor {
  cacheKey: string;
  fileSize: number;
  mimeType: string;
  fileName: string;
  isHevc: boolean;
  needsRemux: boolean;
  duration: number | null;
}

export interface TgRangeStreamHandle {
  cacheKey?: string;
  start: number;
  end: number;
  totalSize: number;
  isPartial: boolean;
  mimeType: string;
  fileName: string;
  stream: Readable;
}

export interface TgBinaryAsset {
  bytes: Buffer;
  mimeType: string;
  fileName?: string;
  cacheKey?: string;
}

export type TgStoryboardStatus = "ready" | "generating" | "unavailable";

export interface TgStoryboardFrame {
  time: number;
  x: number;
  y: number;
  w: number;
  h: number;
}

export interface TgStoryboardManifest {
  status: TgStoryboardStatus;
  cacheKey: string;
  duration: number;
  thumbWidth: number;
  thumbHeight: number;
  cols: number;
  rows: number;
  count: number;
  intervalSeconds: number;
  sheetUrl: string | null;
  frames: TgStoryboardFrame[];
}

export type TgSharedMediaFilter = "videos" | "photos" | "files" | "urls" | "music" | "voice";

export interface TgBridgeLike {
  getStatus(): TgStatus;
  configureCredentials(apiId?: number, apiHash?: string): Promise<TgStatus>;
  startQrLogin(): Promise<TgStatus>;
  sendPhoneCode(phone: string): Promise<TgStatus>;
  submitPhoneCode(code: string): Promise<TgStatus>;
  submitPassword(password: string): Promise<TgStatus>;
  logout(): Promise<TgStatus>;
  clearMediaCache(): Promise<{ clearedBytes: number; status: TgStatus }>;

  getDialogs(opts?: { archived?: boolean; refresh?: boolean }): Promise<TgDialogsResponse>;
  searchDialogs(query: string): Promise<TgDialogSummary[]>;
  getForumTopics(chatId: number): Promise<TgForumTopic[]>;

  getHistory(
    chatId: number,
    opts?: {
      offsetId?: number;
      limit?: number;
      topicId?: number;
      query?: string;
      filter?: TgSharedMediaFilter;
    }
  ): Promise<TgHistoryResponse>;

  getDiscussion(
    chatId: number,
    msgId: number,
    opts?: { offsetId?: number; limit?: number }
  ): Promise<TgDiscussionResponse>;

  sendMessage(
    chatId: number,
    input: {
      text: string;
      replyToMsgId?: number;
      topicId?: number;
    }
  ): Promise<TgMessageSummary>;

  sendUploadedMedia(
    chatId: number,
    input: {
      diskPath: string;
      fileName: string;
      mimeType: string;
      caption?: string;
      replyToMsgId?: number;
      topicId?: number;
      asDocument?: boolean;
    }
  ): Promise<TgMessageSummary>;

  editMessage(chatId: number, msgId: number, text: string): Promise<TgMessageSummary>;
  deleteMessages(chatId: number, msgIds: number[], revoke?: boolean): Promise<void>;
  forwardMessages(
    fromChatId: number,
    toChatId: number,
    msgIds: number[],
    topicId?: number
  ): Promise<TgMessageSummary[]>;

  clickInlineButton(
    chatId: number,
    msgId: number,
    callbackDataBase64: string
  ): Promise<{ message: string | null; isAlert: boolean; url: string | null }>;

  toggleReaction(
    chatId: number,
    msgId: number,
    emoji: string,
    chosen: boolean
  ): Promise<TgMessageSummary | null>;

  markRead(chatId: number, maxId?: number): Promise<void>;

  getAvatar(peerId: number): Promise<TgBinaryAsset | null>;
  getSmallMedia(
    chatId: number,
    msgId: number,
    opts?: { thumb?: boolean }
  ): Promise<TgBinaryAsset | null>;

  getStreamDescriptor(chatId: number, msgId: number): Promise<TgStreamDescriptor>;
  prewarmVideo(chatId: number, msgId: number): Promise<void>;
  openRangeStream(
    chatId: number,
    msgId: number,
    rangeHeader: string | undefined,
    signal?: AbortSignal
  ): Promise<TgRangeStreamHandle>;

  openRemuxStream(
    chatId: number,
    msgId: number,
    startSeconds: number,
    signal?: AbortSignal
  ): Promise<{ mimeType: string; stream: Readable }>;

  getStoryboardManifest(chatId: number, msgId: number): Promise<TgStoryboardManifest>;
  getStoryboardSheet(chatId: number, msgId: number): Promise<TgBinaryAsset | null>;
  getVideoFrame(
    chatId: number,
    msgId: number,
    timeSeconds: number,
    signal?: AbortSignal
  ): Promise<TgBinaryAsset | null>;

  close(): Promise<void>;
}
