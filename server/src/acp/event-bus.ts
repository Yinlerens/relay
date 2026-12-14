export interface WsEventEnvelope {
  type: string;
  sessionId: string;
  payload: unknown;
  ts: number;
  seq: number;
}

export class RelayEventBus {
  private readonly listeners = new Set<(ev: WsEventEnvelope) => void>();
  private readonly recentBuffer: WsEventEnvelope[] = [];
  private nextSeq = 0;

  constructor(private readonly maxBufferSize = 256) {}

  get lastSeq(): number {
    return this.nextSeq;
  }

  subscribe(fn: (ev: WsEventEnvelope) => void): () => void {
    this.listeners.add(fn);
    return () => {
      this.listeners.delete(fn);
    };
  }

  emit(type: string, sessionId: string, payload: unknown): WsEventEnvelope {
    const ev: WsEventEnvelope = {
      type,
      sessionId,
      payload,
      ts: Date.now(),
      seq: ++this.nextSeq,
    };

    if (this.maxBufferSize > 0) {
      this.recentBuffer.push(ev);
      if (this.recentBuffer.length > this.maxBufferSize) {
        this.recentBuffer.splice(0, this.recentBuffer.length - this.maxBufferSize);
      }
    }

    for (const fn of this.listeners) {
      try {
        fn(ev);
      } catch {
        // isolate listener failure
      }
    }
    return ev;
  }

  getRecentSince(sinceSeq: number): WsEventEnvelope[] {
    if (!Number.isFinite(sinceSeq) || sinceSeq < 0) return [];
    return this.recentBuffer.filter((ev) => ev.seq > sinceSeq);
  }
}
