// Shared DataView / linear-memory helpers for MicroCrab Agent Node ABI test harnesses.
export function createWireHelpers(getMemory, getRealloc) {
    const encoder = new TextEncoder();
    const decoder = new TextDecoder('utf-8', { fatal: true });
    const view = () => new DataView(getMemory().buffer);
    const bytes = (at, len) => new Uint8Array(getMemory().buffer, at, len);
    const get8 = at => view().getUint8(at);
    const get32 = at => view().getUint32(at, true);
    const get64 = at => view().getBigUint64(at, true);
    const put8 = (at, value) => view().setUint8(at, value);
    const put32 = (at, value) => view().setUint32(at, value, true);
    const put64 = (at, value) => view().setBigUint64(at, value, true);
    const stringAt = (at, len) => decoder.decode(bytes(at, len));
    const getText = at => stringAt(get32(at), get32(at + 4));
    function alloc(input, alignment = 1) {
        const data = typeof input === 'string' ? encoder.encode(input) : input;
        if (!data.length) return [0, 0];
        const at = getRealloc()(0, 0, alignment, data.length);
        bytes(at, data.length).set(data);
        return [at, data.length];
    }
    function writeList(at, data) {
        const [ptr, len] = alloc(data);
        put32(at, ptr);
        put32(at + 4, len);
    }
    return { view, bytes, get8, get32, get64, put8, put32, put64, stringAt, getText, alloc, writeList };
}
