import { useCallback, useEffect, useRef, useState } from "react";

function embeddedApp() {
  if (typeof window === "undefined" || !window.app) {
    throw new Error("@draftet/app/react hooks must run inside a Draftet App UI frame (or `draftet-app preview`).");
  }
  return window.app;
}

export function getApp() {
  return embeddedApp();
}

export function useUser() {
  const [user] = useState(() => embeddedApp().user ?? null);
  return user;
}

export function useProps() {
  const [props] = useState(() => embeddedApp().props ?? Object.freeze({}));
  return props;
}

export function useEntry() {
  const [entry] = useState(() => embeddedApp().entry || "main");
  return entry;
}

export function useTheme() {
  const [theme, setTheme] = useState(() => {
    if (typeof window === "undefined") return "light";
    if (window.app?.theme === "dark" || window.draftetTheme === "dark") return "dark";
    return "light";
  });

  useEffect(() => {
    if (typeof window === "undefined") return;
    const subscribe = window.app?.onThemeChange ?? window.onThemeChange;
    if (typeof subscribe === "function") {
      return subscribe((next) => {
        if (next === "dark" || next === "light") setTheme(next);
      });
    }
    return undefined;
  }, []);

  return theme;
}

/**
 * Subscribes to a live Draftet App query function via `window.app.subscribe`.
 * Pass `"skip"` as `args` to pause the subscription.
 */
export function useQuery(name, args = {}) {
  const skipped = args === "skip" || !name;
  const serializedArgs = skipped ? null : JSON.stringify(args ?? {});
  const [state, setState] = useState(() => ({
    data: undefined,
    loading: !skipped,
    error: null,
  }));

  useEffect(() => {
    if (skipped) {
      setState({ data: undefined, loading: false, error: null });
      return undefined;
    }

    let active = true;
    const parsedArgs = serializedArgs ? JSON.parse(serializedArgs) : {};
    setState((prev) => ({ data: prev.data, loading: true, error: null }));

    const stop = embeddedApp().subscribe(
      String(name),
      parsedArgs,
      (result) => {
        if (!active) return;
        setState({ data: result, loading: false, error: null });
      },
      (err) => {
        if (!active) return;
        setState((prev) => ({
          data: prev.data,
          loading: false,
          error: err instanceof Error ? err : new Error(String(err)),
        }));
      },
    );

    return () => {
      active = false;
      if (typeof stop === "function") stop();
    };
  }, [name, skipped, serializedArgs]);

  return state;
}

/**
 * Returns a typed mutation runner `{ mutate, pending, error, reset }` wrapping `window.app.mutation`.
 * With `{ offline: true }` a call made without a connection is sent later and resolves with
 * `{ queued: true }`.
 */
export function useMutation(name, { offline = false } = {}) {
  const [pending, setPending] = useState(false);
  const [error, setError] = useState(null);
  const mountedRef = useRef(true);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  const mutate = useCallback(
    async (args = {}) => {
      setPending(true);
      setError(null);
      try {
        const result = await embeddedApp().mutation(String(name), args, { offline });
        if (mountedRef.current) setPending(false);
        return result;
      } catch (err) {
        const normalized = err instanceof Error ? err : new Error(String(err));
        if (mountedRef.current) {
          setPending(false);
          setError(normalized);
        }
        throw normalized;
      }
    },
    [name, offline],
  );

  const reset = useCallback(() => setError(null), []);

  return { mutate, pending, error, reset };
}

/**
 * Returns a typed action runner `{ run, pending, error, reset }` wrapping `window.app.action`.
 */
export function useAction(name) {
  const [pending, setPending] = useState(false);
  const [error, setError] = useState(null);
  const mountedRef = useRef(true);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  const run = useCallback(
    async (args = {}) => {
      setPending(true);
      setError(null);
      try {
        const result = await embeddedApp().action(String(name), args);
        if (mountedRef.current) setPending(false);
        return result;
      } catch (err) {
        const normalized = err instanceof Error ? err : new Error(String(err));
        if (mountedRef.current) {
          setPending(false);
          setError(normalized);
        }
        throw normalized;
      }
    },
    [name],
  );

  const reset = useCallback(() => setError(null), []);

  return { run, pending, error, reset };
}

/**
 * Loads workspace users visible on this app (`window.app.listUsers`).
 */
export function useUsers(query = "") {
  const [state, setState] = useState({ data: undefined, loading: true, error: null });

  useEffect(() => {
    let active = true;
    const app = embeddedApp();
    if (typeof app.listUsers !== "function") {
      setState({ data: [], loading: false, error: null });
      return undefined;
    }
    setState((prev) => ({ data: prev.data, loading: true, error: null }));
    app
      .listUsers(query)
      .then(
        (people) => active && setState({ data: people, loading: false, error: null }),
        (err) => active && setState({ data: undefined, loading: false, error: err instanceof Error ? err : new Error(String(err)) }),
      );
    return () => {
      active = false;
    };
  }, [query]);

  return state;
}

/**
 * Resolves a workspace file asset id (or `/api/files/<id>` / `file:<id>`) to a frame-local
 * `blob:` URL usable in `<img src={...}>` even when external images are disabled.
 */
export function useFileUrl(fileId) {
  const [url, setUrl] = useState(null);

  useEffect(() => {
    if (!fileId) {
      setUrl(null);
      return undefined;
    }
    let active = true;
    const app = embeddedApp();
    if (typeof app.resolveFile !== "function") return undefined;
    app.resolveFile(fileId).then(
      (resolved) => active && setUrl(resolved ?? null),
      () => active && setUrl(null),
    );
    return () => {
      active = false;
    };
  }, [fileId]);

  return url;
}

export function openRow(rowId) {
  embeddedApp().openRow(rowId);
}
