// Saturn Web Widevine DRM bridge (lazy-loaded Shaka Player + same-origin proxy filter).
// Runs EME/MSE playback on a dedicated <audio> element that bypasses Web Audio API
// AudioContext (browsers mute createMediaElementSource on EME-protected elements).
(function () {
  var SHAKA_CDNS = [
    'https://cdn.jsdelivr.net/npm/shaka-player@4.13.6/dist/shaka-player.compiled.js',
    'https://unpkg.com/shaka-player@4.13.6/dist/shaka-player.compiled.js',
  ];

  var shakaLoadPromise = null;
  var player = null;
  var attachedElement = null;
  var errorCallback = null;

  function loadScript(url) {
    return new Promise(function (resolve, reject) {
      var script = document.createElement('script');
      script.src = url;
      script.async = true;
      script.onload = function () {
        resolve();
      };
      script.onerror = function () {
        if (script.parentNode) script.parentNode.removeChild(script);
        reject(new Error('Failed to load ' + url));
      };
      document.head.appendChild(script);
    });
  }

  function ensureShakaLoaded() {
    if (window.shaka && window.shaka.Player) {
      return Promise.resolve(window.shaka);
    }
    if (shakaLoadPromise) return shakaLoadPromise;

    shakaLoadPromise = (function tryNext(index) {
      if (index >= SHAKA_CDNS.length) {
        shakaLoadPromise = null;
        return Promise.reject(
          new Error('Could not load Shaka Player for Widevine DRM playback.')
        );
      }
      return loadScript(SHAKA_CDNS[index])
        .then(function () {
          if (!window.shaka || !window.shaka.Player) {
            return tryNext(index + 1);
          }
          window.shaka.polyfill.installAll();
          return window.shaka;
        })
        .catch(function () {
          return tryNext(index + 1);
        });
    })(0);

    return shakaLoadPromise;
  }

  function formatShakaError(err) {
    if (!err) return 'Unknown Widevine DRM playback error';
    if (typeof err === 'string') return err;
    var code = err.code !== undefined ? ' (code ' + err.code + ')' : '';
    var detail = err.message || (err.data && err.data.length ? String(err.data[0]) : '');
    return 'Widevine DRM playback error' + code + (detail ? ': ' + detail : '');
  }

  function unwrapProxiedUrl(uri) {
    if (typeof uri !== 'string') return uri;
    try {
      var parsed = new URL(uri, window.location.origin);
      if (parsed.origin === window.location.origin && parsed.pathname === '/api/proxy') {
        var target = parsed.searchParams.get('url');
        if (target) return target;
      }
    } catch (_) {}
    return uri;
  }

  async function ensurePlayer(audioElement) {
    var shaka = await ensureShakaLoaded();
    if (!shaka.Player.isBrowserSupported()) {
      throw new Error('This browser does not support MSE/EME Widevine playback.');
    }
    if (player && attachedElement === audioElement) {
      return { shaka: shaka, player: player };
    }
    if (player) {
      try {
        await player.destroy();
      } catch (_) {}
      player = null;
      attachedElement = null;
    }
    player = new shaka.Player();
    player.addEventListener('error', function (event) {
      var detail = event && event.detail ? event.detail : event;
      if (typeof errorCallback === 'function') {
        errorCallback(formatShakaError(detail));
      }
    });
    await player.attach(audioElement);
    attachedElement = audioElement;
    return { shaka: shaka, player: player };
  }

  window.saturnWebDrm = {
    isSupported: function () {
      return Boolean(
        window.isSecureContext &&
          navigator.requestMediaKeySystemAccess &&
          window.MediaSource
      );
    },

    setErrorCallback: function (cb) {
      errorCallback = typeof cb === 'function' ? cb : null;
    },

    load: async function (
      audioElement,
      manifestUrl,
      licenseUrl,
      licenseHeadersJson,
      streamHeadersJson,
      proxyBaseUrl,
      startTimeSec
    ) {
      if (!window.isSecureContext || !navigator.requestMediaKeySystemAccess) {
        throw new Error(
          'Widevine DRM requires HTTPS or localhost (Encrypted Media Extensions are disabled on insecure origins).'
        );
      }

      var ctx = await ensurePlayer(audioElement);
      var shaka = ctx.shaka;
      var p = ctx.player;

      p.configure({
        drm: {
          servers: {
            'com.widevine.alpha': licenseUrl,
          },
          advanced: {
            'com.widevine.alpha': {
              audioRobustness: 'SW_SECURE_CRYPTO',
              videoRobustness: 'SW_SECURE_CRYPTO',
            },
          },
        },
        streaming: {
          bufferingGoal: 20,
          rebufferingGoal: 2,
          ignoreTextStreamFailures: true,
        },
      });

      var netEngine = p.getNetworkingEngine();
      netEngine.clearAllRequestFilters();
      netEngine.clearAllResponseFilters();

      var originApiPrefix = window.location.origin + '/api/';
      var reqTypes = shaka.net.NetworkingEngine.RequestType;

      netEngine.registerRequestFilter(function (type, request) {
        if (request.uris && request.uris.length > 0 && proxyBaseUrl) {
          request.uris = request.uris.map(function (uri) {
            if (
              typeof uri === 'string' &&
              (uri.indexOf('http://') === 0 || uri.indexOf('https://') === 0) &&
              uri.indexOf(originApiPrefix) !== 0
            ) {
              return proxyBaseUrl + '?url=' + encodeURIComponent(uri);
            }
            return uri;
          });
        }
        if (type === reqTypes.LICENSE) {
          request.headers['Content-Type'] = 'application/octet-stream';
          if (licenseHeadersJson && licenseHeadersJson !== '{}') {
            request.headers['X-Saturn-Headers'] = licenseHeadersJson;
          }
        } else if (streamHeadersJson && streamHeadersJson !== '{}') {
          request.headers['X-Saturn-Headers'] = streamHeadersJson;
        }
      });

      // Restore the original upstream URI on proxied responses so Shaka resolves
      // relative HLS segment/init-map URLs against the upstream CDN, not /api/proxy.
      netEngine.registerResponseFilter(function (_type, response) {
        if (response && response.uri) {
          response.uri = unwrapProxiedUrl(response.uri);
        }
        if (response && response.originalUri) {
          response.originalUri = unwrapProxiedUrl(response.originalUri);
        }
      });

      var startTime =
        typeof startTimeSec === 'number' && isFinite(startTimeSec) && startTimeSec > 0
          ? startTimeSec
          : undefined;
      await p.load(manifestUrl, startTime);
    },

    unload: async function () {
      if (!player) return;
      try {
        await player.unload();
      } catch (_) {}
    },

    destroy: async function () {
      errorCallback = null;
      if (!player) return;
      try {
        await player.destroy();
      } catch (_) {}
      player = null;
      attachedElement = null;
    },
  };
})();
