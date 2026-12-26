type Message = { join_ref: string | null; ref: string | null; topic: string; event: string; payload: unknown };

/**
 * Socket options for getting larger messages gzipped, as binary ones
 * (`BackendWeb.SocketTransfer.GzipSerializer`). An older server takes this version for 2.0.0 and
 * sends all as text, as does any server to a browser that can't unpack.
 */
export function gzipOptions() {
  return typeof DecompressionStream === "undefined" ? {} : { vsn: "2.0.1", decode: orderedDecoder() };
}

/**
 * Unpacking takes a moment, and the order of messages matters: those that come meanwhile wait.
 * Phoenix drops them if their connection is gone by then.
 */
export function orderedDecoder() {
  let last: Promise<void> | null = null;

  return (raw: string | ArrayBuffer, callback: (message: Message) => void) => {
    if (typeof raw === "string" && !last) return callback(parse(raw));

    const turn: Promise<void> = Promise.allSettled([typeof raw === "string" ? raw : gunzip(raw), last]).then(([text]) => {
      if (last === turn) last = null;
      if (text.status === "rejected") throw text.reason;
      callback(parse(text.value));
    });
    last = turn;
  };
}

function parse(text: string): Message {
  const [join_ref, ref, topic, event, payload] = JSON.parse(text);
  return { join_ref, ref, topic, event, payload };
}

const gunzip = (data: ArrayBuffer) =>
  new Response(new Blob([data]).stream().pipeThrough(new DecompressionStream("gzip"))).text();
