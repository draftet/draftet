const attempts = 3;
const overMs = 2 * 60_000;

/** Tells what keeps failing though the server is there: it mustn't hold up what comes after it. */
export class Stuck {
  private readonly failures = new Map<string, { count: number; since: number }>();

  /** Notes that `id` failed; whether to go on without it. */
  failed(id: string, now = Date.now()): boolean {
    const { count, since } = this.failures.get(id) ?? { count: 0, since: now };
    if (count + 1 >= attempts && now - since >= overMs) {
      this.failures.delete(id);
      return true;
    }
    this.failures.set(id, { count: count + 1, since });
    return false;
  }
}
