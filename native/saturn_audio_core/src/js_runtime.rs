//! Embedded ES2023 JavaScript runtime powered by QuickJS-NG (`rquickjs`).
//!
//! Runs each JS runtime on a dedicated OS thread with an 8 MB stack so deep
//! AST parsing / solver scripts never overflow default 1 MB mobile/Windows
//! stacks and calls from any thread/isolate are serialized cleanly.

use rquickjs::{CatchResultExt, Context, Runtime, Value};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc};
use std::thread;
use std::time::{Duration, Instant};

const JS_THREAD_STACK_SIZE: usize = 8 * 1024 * 1024; // 8 MB stack for deep JS/AST recursion
const JS_MEMORY_LIMIT: usize = 512 * 1024 * 1024; // 512 MB cap (Meriyah AST of ~2.5 MB base.js peaks ~160-220 MB, then GC reclaims it)
const JS_MAX_STACK_SIZE: usize = 4 * 1024 * 1024; // 4 MB QuickJS stack limit
const JS_EVAL_TIMEOUT: Duration = Duration::from_secs(20);

/// Minimal web-standard globals (`console`, `URLSearchParams`, `URL`) that
/// standalone JS runtimes lack but browser-targeted scripts (e.g. yt-dlp /
/// YouTube player solvers) expect.
const BOOTSTRAP_SHIM_JS: &str = r#"
(function(g) {
  if (typeof g.console === 'undefined') {
    const noop = function() {};
    g.console = { log: noop, warn: noop, error: noop, info: noop, debug: noop };
  }

  if (typeof g.URLSearchParams === 'undefined') {
    class URLSearchParams {
      constructor(init) {
        this._entries = [];
        if (typeof init === 'string') {
          const s = init.startsWith('?') ? init.slice(1) : init;
          if (s.length > 0) {
            for (const part of s.split('&')) {
              if (!part) continue;
              const idx = part.indexOf('=');
              const rawK = idx >= 0 ? part.slice(0, idx) : part;
              const rawV = idx >= 0 ? part.slice(idx + 1) : '';
              this._entries.push([
                decodeURIComponent(rawK.replace(/\+/g, ' ')),
                decodeURIComponent(rawV.replace(/\+/g, ' ')),
              ]);
            }
          }
        } else if (init && typeof init[Symbol.iterator] === 'function') {
          for (const pair of init) {
            if (pair && pair.length >= 2) {
              this._entries.push([String(pair[0]), String(pair[1])]);
            }
          }
        } else if (init && typeof init === 'object') {
          for (const k of Object.keys(init)) {
            this._entries.push([String(k), String(init[k])]);
          }
        }
      }
      append(name, value) { this._entries.push([String(name), String(value)]); }
      delete(name) {
        const k = String(name);
        this._entries = this._entries.filter(e => e[0] !== k);
      }
      get(name) {
        const k = String(name);
        const found = this._entries.find(e => e[0] === k);
        return found ? found[1] : null;
      }
      getAll(name) {
        const k = String(name);
        return this._entries.filter(e => e[0] === k).map(e => e[1]);
      }
      has(name) {
        const k = String(name);
        return this._entries.some(e => e[0] === k);
      }
      set(name, value) {
        const k = String(name);
        const v = String(value);
        let replaced = false;
        const next = [];
        for (const e of this._entries) {
          if (e[0] === k) {
            if (!replaced) { next.push([k, v]); replaced = true; }
          } else {
            next.push(e);
          }
        }
        if (!replaced) next.push([k, v]);
        this._entries = next;
      }
      forEach(cb, thisArg) {
        for (const [k, v] of this._entries) cb.call(thisArg, v, k, this);
      }
      entries() { return this._entries[Symbol.iterator](); }
      keys() { return this._entries.map(e => e[0])[Symbol.iterator](); }
      values() { return this._entries.map(e => e[1])[Symbol.iterator](); }
      [Symbol.iterator]() { return this.entries(); }
      toString() {
        return this._entries
          .map(([k, v]) => encodeURIComponent(k) + '=' + encodeURIComponent(v))
          .join('&');
      }
    }
    g.URLSearchParams = URLSearchParams;
  }

  if (typeof g.URL === 'undefined') {
    const URL_RE = /^([a-zA-Z][a-zA-Z0-9+.-]*:)\/\/([^\/?#]*)([^?#]*)(\?[^#]*)?(#.*)?$/;
    class URL {
      constructor(input, base) {
        let str = String(input);
        if (base !== undefined) {
          const b = base instanceof URL ? base : new URL(base);
          if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(str)) {
            if (str.startsWith('//')) {
              str = b.protocol + str;
            } else if (str.startsWith('/')) {
              str = b.origin + str;
            } else if (str.startsWith('?')) {
              str = b.origin + b.pathname + str;
            } else if (str.startsWith('#')) {
              str = b.origin + b.pathname + b.search + str;
            } else {
              const dir = b.pathname.replace(/\/[^\/]*$/, '/');
              str = b.origin + dir + str;
            }
          }
        }
        const m = URL_RE.exec(str);
        if (!m) throw new TypeError('Invalid URL: ' + str);
        this.protocol = m[1].toLowerCase();
        this.host = m[2] || '';
        const colon = this.host.lastIndexOf(':');
        if (colon >= 0 && !this.host.endsWith(']')) {
          this.hostname = this.host.slice(0, colon);
          this.port = this.host.slice(colon + 1);
        } else {
          this.hostname = this.host;
          this.port = '';
        }
        this.origin = this.protocol + '//' + this.host;
        this.pathname = m[3] || '/';
        this._searchParams = new g.URLSearchParams(m[4] || '');
        this.hash = m[5] || '';
      }
      get search() {
        const s = this._searchParams.toString();
        return s ? '?' + s : '';
      }
      set search(v) {
        this._searchParams = new g.URLSearchParams(String(v || ''));
      }
      get searchParams() { return this._searchParams; }
      get href() { return this.origin + this.pathname + this.search + this.hash; }
      set href(v) {
        const parsed = new URL(v);
        this.protocol = parsed.protocol;
        this.host = parsed.host;
        this.hostname = parsed.hostname;
        this.port = parsed.port;
        this.origin = parsed.origin;
        this.pathname = parsed.pathname;
        this._searchParams = parsed._searchParams;
        this.hash = parsed.hash;
      }
      toString() { return this.href; }
      toJSON() { return this.href; }
    }
    g.URL = URL;
  }
})(globalThis);
"#;

enum JsCmd {
    Eval {
        code: String,
        reply: mpsc::SyncSender<Result<String, String>>,
    },
    Shutdown,
}

pub struct SaturnJsRuntime {
    tx: mpsc::Sender<JsCmd>,
    worker: Option<thread::JoinHandle<()>>,
}

impl SaturnJsRuntime {
    pub fn new() -> Result<Self, String> {
        let (tx, rx) = mpsc::channel::<JsCmd>();
        let (init_tx, init_rx) = mpsc::sync_channel::<Result<(), String>>(1);

        let worker = thread::Builder::new()
            .name("saturn-js-runtime".into())
            .stack_size(JS_THREAD_STACK_SIZE)
            .spawn(move || {
                let rt = match Runtime::new() {
                    Ok(rt) => rt,
                    Err(e) => {
                        let _ = init_tx.send(Err(format!("QuickJS Runtime::new failed: {e}")));
                        return;
                    }
                };
                rt.set_memory_limit(JS_MEMORY_LIMIT);
                rt.set_max_stack_size(JS_MAX_STACK_SIZE);

                // Shared deadline epoch-ms checked only every 16,384 interrupt ticks
                // so hot AST parsing loops never pay a syscall or mutex per iteration.
                let deadline_ms = Arc::new(std::sync::atomic::AtomicU64::new(0));
                let cancelled = Arc::new(AtomicBool::new(false));
                let start_instant = Instant::now();
                {
                    let deadline_cb = Arc::clone(&deadline_ms);
                    let cancelled_cb = Arc::clone(&cancelled);
                    let mut ticks: u32 = 0;
                    rt.set_interrupt_handler(Some(Box::new(move || {
                        ticks = ticks.wrapping_add(1);
                        if (ticks & 0x3FFF) != 0 {
                            return false;
                        }
                        if cancelled_cb.load(Ordering::Relaxed) {
                            return true;
                        }
                        let limit = deadline_cb.load(Ordering::Relaxed);
                        if limit != 0 && start_instant.elapsed().as_millis() as u64 >= limit {
                            return true;
                        }
                        false
                    })));
                }

                let ctx = match Context::full(&rt) {
                    Ok(ctx) => ctx,
                    Err(e) => {
                        let _ = init_tx.send(Err(format!("QuickJS Context::full failed: {e}")));
                        return;
                    }
                };

                // Install minimal web-standard globals (URL, URLSearchParams, console).
                let bootstrap_res = ctx.with(|ctx| -> Result<(), String> {
                    ctx.eval::<(), _>(BOOTSTRAP_SHIM_JS)
                        .catch(&ctx)
                        .map_err(|e| format!("JS bootstrap failed: {e:?}"))
                });
                if let Err(e) = bootstrap_res {
                    let _ = init_tx.send(Err(e));
                    return;
                }

                let _ = init_tx.send(Ok(()));

                while let Ok(cmd) = rx.recv() {
                    match cmd {
                        JsCmd::Eval { code, reply } => {
                            let limit = start_instant.elapsed().as_millis() as u64
                                + JS_EVAL_TIMEOUT.as_millis() as u64;
                            deadline_ms.store(limit, Ordering::Relaxed);
                            let result = ctx.with(|ctx| -> Result<String, String> {
                                match ctx.eval::<Value, _>(code.as_str()).catch(&ctx) {
                                    Ok(val) => value_to_string(&ctx, val),
                                    Err(err) => Err(format!("{err}")),
                                }
                            });
                            deadline_ms.store(0, Ordering::Relaxed);
                            // Reclaim temporary AST allocations immediately after large parses
                            // without paying a full mark-sweep GC on tiny preprocessed solves.
                            if code.len() > 32 * 1024 {
                                rt.run_gc();
                            }
                            let _ = reply.send(result);
                        }
                        JsCmd::Shutdown => {
                            cancelled.store(true, Ordering::Relaxed);
                            break;
                        }
                    }
                }
            })
            .map_err(|e| format!("Failed to spawn JS runtime thread: {e}"))?;

        match init_rx.recv() {
            Ok(Ok(())) => Ok(Self {
                tx,
                worker: Some(worker),
            }),
            Ok(Err(e)) => {
                let _ = worker.join();
                Err(e)
            }
            Err(_) => {
                let _ = worker.join();
                Err("JS runtime thread exited during initialization".into())
            }
        }
    }

    pub fn eval(&self, code: &str) -> Result<String, String> {
        let (reply_tx, reply_rx) = mpsc::sync_channel(1);
        self.tx
            .send(JsCmd::Eval {
                code: code.to_owned(),
                reply: reply_tx,
            })
            .map_err(|_| "JS runtime thread is closed".to_string())?;
        reply_rx
            .recv()
            .map_err(|_| "JS runtime thread terminated during eval".to_string())?
    }
}

impl Drop for SaturnJsRuntime {
    fn drop(&mut self) {
        let _ = self.tx.send(JsCmd::Shutdown);
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
    }
}

fn value_to_string<'js>(ctx: &rquickjs::Ctx<'js>, val: Value<'js>) -> Result<String, String> {
    if val.is_undefined() || val.is_null() {
        return Ok(String::new());
    }
    if let Some(s) = val.as_string() {
        return s
            .to_string()
            .map_err(|e| format!("Failed to decode JS string: {e}"));
    }
    if let Some(b) = val.as_bool() {
        return Ok(if b { "true" } else { "false" }.to_string());
    }
    if let Some(i) = val.as_int() {
        return Ok(i.to_string());
    }
    if let Some(f) = val.as_float() {
        return Ok(f.to_string());
    }
    // Fall back to JS String(val)
    match val.get::<rquickjs::Coerced<String>>().catch(ctx) {
        Ok(coerced) => Ok(coerced.0),
        Err(e) => Err(format!("Failed to coerce JS value to string: {e}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn eval_basic_es2023_and_persistent_state() {
        let rt = SaturnJsRuntime::new().expect("create runtime");
        assert_eq!(rt.eval("1 + 2").unwrap(), "3");
        rt.eval("globalThis.answer = 42;").unwrap();
        assert_eq!(rt.eval("String(globalThis.answer)").unwrap(), "42");
    }

    #[test]
    fn eval_url_and_proxy_globals_shim() {
        let rt = SaturnJsRuntime::new().expect("create runtime");
        let res = rt
            .eval(
                r#"
                const u = new URL('https://www.youtube.com/watch?v=yt-dlp-wins&t=10');
                u.searchParams.set('n', 'abc123');
                JSON.stringify({
                  host: u.hostname,
                  v: u.searchParams.get('v'),
                  n: u.searchParams.get('n'),
                  href: u.href,
                });
                "#,
            )
            .unwrap();
        assert!(res.contains("\"host\":\"www.youtube.com\""));
        assert!(res.contains("\"v\":\"yt-dlp-wins\""));
        assert!(res.contains("\"n\":\"abc123\""));
    }

    #[test]
    fn eval_reports_js_exceptions() {
        let rt = SaturnJsRuntime::new().expect("create runtime");
        let err = rt.eval("throw new Error('boom');").unwrap_err();
        assert!(err.contains("boom"), "unexpected error: {err}");
    }
}
