enum OCNoteFormattingCommand: String, CaseIterable {
  case bold, italic, underline, strike, heading, bullets, numbered, tasks, quote, undo, redo,
    heading1, heading3
}

struct OCNoteFormattingState: Equatable {
  let active: Set<OCNoteFormattingCommand>
  let canUndo: Bool
  let canRedo: Bool

  init?(_ values: [String: Any]) {
    guard values.count == 3, let ids = values["active"] as? [String],
      ids.count <= OCNoteFormattingCommand.allCases.count,
      let undo = values["canUndo"] as? Bool, let redo = values["canRedo"] as? Bool
    else { return nil }
    let commands = Set(ids.compactMap(OCNoteFormattingCommand.init(rawValue:)))
    guard commands.count == ids.count, !commands.contains(.undo), !commands.contains(.redo)
    else { return nil }
    active = commands
    canUndo = undo
    canRedo = redo
  }

  func available(_ command: OCNoteFormattingCommand) -> Bool {
    switch command {
    case .undo: canUndo
    case .redo: canRedo
    default: true
    }
  }
}

enum OCNoteEditableBridge {
  static let bootstrap = #"""
    const key = '__raiunOCNoteEditSession';
    const emptyResponseLimit = 64;
    const envelopeLimit = maxBytes * 6 + 128;
    const encoder = new TextEncoder();
    const ownsPage = () => window === top && location.href === page;
    if (!ownsPage() || !document.querySelector('#editor') || Object.hasOwn(window, key)) {
      throw new Error('Unexpected note page');
    }
    const channel = new MessageChannel();
    const port = channel.port1;
    let status = 'loading';
    let pending;
    let lastSnapshotID = 0;
    let observing = false;
    let latest;
    let waiting;
    let formatting;
    let waitingForFormatting;

    function deliverFormatting() {
      if (!waitingForFormatting || !formatting) return;
      waitingForFormatting.resolve(formatting);
      formatting = waitingForFormatting = undefined;
    }

    function deliverChange() {
      if (!waiting || !latest) return;
      waiting.resolve(latest);
      waiting = latest = undefined;
    }

    function recordChange(document) {
      latest = document === undefined
        ? { id: String(lastSnapshotID), unavailable: 'true' }
        : { id: String(lastSnapshotID), document };
      deliverChange();
    }

    function conclude(value, failed = false) {
      if (!pending) return;
      const request = pending;
      pending = undefined;
      clearTimeout(request.timeout);
      if (failed) request.reject(value);
      else request.resolve(value);
    }

    function retire() {
      if (status === 'retired') return;
      status = 'retired';
      waitingForFormatting?.reject(new Error('Note session unavailable'));
      waitingForFormatting = formatting = undefined;
      waiting?.reject(new Error('Note session unavailable'));
      waiting = latest = undefined;
      port.close();
      const editor = document.querySelector('.ProseMirror');
      if (editor) {
        editor.contentEditable = 'false';
        editor.inert = true;
      }
      conclude(new Error('Note session unavailable'), true);
    }

    function exchange(kind, request, ms) {
      if (pending) throw new Error('Overlapping note operation');
      return new Promise((resolve, reject) => {
        const timeout = setTimeout(() => {
          if (kind === 'snapshot') conclude(new Error('Note snapshot unavailable'), true);
          else retire();
        }, ms);
        pending = { kind, id: request.id, resolve, reject, timeout };
        try { port.postMessage(JSON.stringify(request)); } catch { retire(); }
      });
    }

    function exactKeys(value, expected) {
      return value && typeof value === 'object' && !Array.isArray(value) &&
        Object.keys(value).length === expected.length &&
        expected.every(key => Object.hasOwn(value, key));
    }

    port.onmessage = ({ data }) => {
      if (!ownsPage() || typeof data !== 'string') {
        retire();
        return;
      }
      if (data.length > envelopeLimit || encoder.encode(data).length > envelopeLimit) {
        // A pasted document may exceed the transfer ceiling. Keep the page editable.
        latest = undefined;
        if (status !== 'ready') retire();
        else if (observing && pending?.kind !== 'snapshot') recordChange();
        return;
      }
      try {
        const reply = JSON.parse(data);
        if (data.length <= emptyResponseLimit && exactKeys(reply, ['type'])) {
          if (status === 'loading' && pending?.kind === 'load' && reply.type === 'ready') {
            const editor = document.querySelector('.ProseMirror');
            if (!editor?.isContentEditable ||
                getComputedStyle(editor).whiteSpace !== 'pre-wrap') throw new Error();
            status = 'ready';
            conclude('ready');
            return;
          }
          if (reply.type === 'unsupported') {
            if (status === 'loading' && pending?.kind === 'load') conclude('unsupported');
            retire();
            return;
          }
        }
        if (status === 'ready') {
          if (data.length <= 384 && reply.type === 'formatting' &&
              exactKeys(reply, ['type', 'active', 'canUndo', 'canRedo']) &&
              Array.isArray(reply.active) && reply.active.length <= commands.length &&
              reply.active.every(id => commands.includes(id) && id !== 'undo' && id !== 'redo') &&
              new Set(reply.active).size === reply.active.length &&
              typeof reply.canUndo === 'boolean' && typeof reply.canRedo === 'boolean') {
            formatting = { active: reply.active, canUndo: reply.canUndo, canRedo: reply.canRedo };
            deliverFormatting();
            return;
          }
          // Only an explicitly subscribed editor can pull the latest change. Never blur for it.
          if (exactKeys(reply, ['type', 'document']) && reply.type === 'change' &&
              typeof reply.document === 'string') {
            if (!observing || pending?.kind === 'snapshot') return;
            recordChange(reply.document.length <= maxBytes && reply.document.isWellFormed() &&
              encoder.encode(reply.document).length <= maxBytes ? reply.document : undefined);
            return;
          }
          if (exactKeys(reply, ['type', 'id', 'document']) && reply.type === 'snapshot' &&
              Number.isSafeInteger(reply.id) && reply.id > 0 && reply.id <= lastSnapshotID &&
              typeof reply.document === 'string' && reply.document.isWellFormed()) {
            // A response to a request that timed out cannot resolve a newer request.
            if (pending?.kind !== 'snapshot' || reply.id !== pending.id) return;
            if (reply.document.length > maxBytes || encoder.encode(reply.document).length > maxBytes) {
              conclude(new Error('Note snapshot unavailable'), true);
            } else {
              latest = undefined;
              conclude({ id: String(reply.id), document: reply.document });
            }
            return;
          }
        }
      } catch {
        retire();
        return;
      }
      retire();
    };

    Object.defineProperty(window, key, { value: async (ticket, operation, value) => {
      if (ticket !== owner || !ownsPage()) throw new Error('Unexpected note session');
      if (operation === 'status') return status;
      if (operation === 'retire') {
        retire();
        return 'retired';
      }
      if (status !== 'ready') throw new Error('Note session unavailable');
      if (operation === 'nextFormatting') {
        if (waitingForFormatting) throw new Error('Overlapping format request');
        return new Promise((resolve, reject) => {
          waitingForFormatting = { resolve, reject };
          deliverFormatting();
        });
      }
      if (operation === 'nextChange') {
        if (waiting) throw new Error('Overlapping change request');
        observing = true;
        return new Promise((resolve, reject) => {
          waiting = { resolve, reject };
          deliverChange();
        });
      }
      if (pending) throw new Error('Note session unavailable');
      if (operation === 'command') {
        if (!commands.includes(value)) throw new Error('Unknown formatting command');
        port.postMessage(JSON.stringify({ type: 'command', command: value }));
        return 'queued';
      }
      if (operation !== 'snapshot' || !Number.isSafeInteger(value) || value <= lastSnapshotID) {
        throw new Error('Invalid snapshot request');
      }
      lastSnapshotID = value;
      const snapshot = await exchange('snapshot', { type: 'snapshot', id: value }, 1800);
      if (status !== 'ready' || !ownsPage()) {
        retire();
        throw new Error('Unexpected note session');
      }
      return snapshot;
    }});

    port.start();
    try {
      window.dispatchEvent(new MessageEvent('message', {
        data: 'raiun-ocnote', ports: [channel.port2],
      }));
      const outcome = await exchange('load', {
        type: 'load', document: source, readOnly: false, formattingState: true,
        label, imageLabel, foreground, background, dark,
      }, 9000);
      if (!ownsPage() || (outcome === 'ready' && status !== 'ready')) throw new Error();
      return outcome;
    } catch {
      retire();
      throw new Error('Note session unavailable');
    }
    """#

  static let call = #"""
    if (window !== top || location.href !== page ||
        typeof window.__raiunOCNoteEditSession !== 'function') {
      throw new Error('Unexpected note page');
    }
    const result = await window.__raiunOCNoteEditSession(owner, operation, value);
    if (window !== top || location.href !== page) throw new Error('Unexpected note page');
    return result;
    """#
}
