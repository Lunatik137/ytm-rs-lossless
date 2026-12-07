(function (global) {
  'use strict';

  var _providers = Object.create(null);
  var _listeners = Object.create(null);
  var _onlineRequested = false;

  function _asArray(v) {
    return Array.isArray(v) ? v : (v ? [v] : []);
  }

  function _safeJsonParse(text) {
    if (!text) return null;
    try { return JSON.parse(text); } catch (_) { return null; }
  }

  function _shapeHttpReply(raw) {
    if (!raw || typeof raw !== 'object') {
      return { status: 0, ok: false, headers: {}, body: '', error: 'invalid response', text: function () { return ''; }, json: function () { return null; } };
    }
    var bodyStr = typeof raw.body === 'string' ? raw.body : '';
    var headersObj = (raw.headers && typeof raw.headers === 'object') ? raw.headers : {};
    var reply = {
      status: Number(raw.status || 0),
      ok: !!raw.ok,
      headers: headersObj,
      body: bodyStr,
      text: function () { return bodyStr; },
      json: function () { return bodyStr ? JSON.parse(bodyStr) : null; }
    };
    if (raw.error) reply.error = String(raw.error);
    return reply;
  }

  function _doHttpRequest(opts) {
    var req = (opts && typeof opts === 'object') ? Object.assign({}, opts) : { url: String(opts || '') };
    if (req.body !== undefined && req.body !== null && typeof req.body !== 'string') {
      req.body = JSON.stringify(req.body);
    }
    var rawStr = __hostHttpRequest(JSON.stringify(req));
    var raw = _safeJsonParse(rawStr) || { error: 'empty host reply' };
    if (raw.error && !raw.status) {
      throw new Error(String(raw.error));
    }
    return _shapeHttpReply(raw);
  }

  function httpFn(opts) {
    return _doHttpRequest(opts);
  }
  httpFn.request = _doHttpRequest;
  httpFn.get = function (url, opts) {
    var o = (opts && typeof opts === 'object') ? Object.assign({}, opts) : {};
    o.url = String(url || o.url || '');
    o.method = 'GET';
    return _doHttpRequest(o);
  };
  httpFn.post = function (url, body, opts) {
    var o = (opts && typeof opts === 'object') ? Object.assign({}, opts) : {};
    o.url = String(url || o.url || '');
    o.method = 'POST';
    if (body !== undefined) o.body = body;
    return _doHttpRequest(o);
  };
  httpFn.all = function (requests) {
    var list = Array.isArray(requests) ? requests : [];
    var shaped = list.map(function (req) {
      var o = (req && typeof req === 'object') ? Object.assign({}, req) : {};
      if (o.body !== undefined && o.body !== null && typeof o.body !== 'string') {
        o.body = JSON.stringify(o.body);
      }
      return o;
    });
    var rawStr = __hostHttpAll(JSON.stringify(shaped));
    var arr = _safeJsonParse(rawStr);
    if (!Array.isArray(arr)) {
      return shaped.map(function () { return _shapeHttpReply({ error: 'http.all failed' }); });
    }
    return arr.map(_shapeHttpReply);
  };

  function encodeQuery(params) {
    if (!params || typeof params !== 'object') return '';
    var parts = [];
    var keys = Object.keys(params);
    for (var i = 0; i < keys.length; i++) {
      var k = keys[i];
      var v = params[k];
      if (v === undefined || v === null) continue;
      if (Array.isArray(v)) {
        for (var j = 0; j < v.length; j++) {
          if (v[j] !== undefined && v[j] !== null) {
            parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(v[j])));
          }
        }
      } else {
        parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(v)));
      }
    }
    return parts.join('&');
  }

  function formatLogArgs(args) {
    var out = [];
    for (var i = 0; i < args.length; i++) {
      var a = args[i];
      if (typeof a === 'string') out.push(a);
      else if (a === undefined) out.push('undefined');
      else {
        try { out.push(JSON.stringify(a)); } catch (_) { out.push(String(a)); }
      }
    }
    return out.join(' ');
  }

  var featuresList = [
    'audio.source',
    'audio.quality',
    'audio.manifest',
    'audio.ahead',
    'audio.expires',
    'download.source',
    'http.all',
    'status',
    'results',
    'settings.section',
    'catalog',
    'util.sleep',
    'webview.auth'
  ];
  if (__hostHasRace()) {
    featuresList.push('sources.race');
  }

  var myspoti = {
    features: featuresList,
    extension: {
      id: __extId(),
      name: __extName(),
      version: __extVersion()
    },
    log: function () {
      __hostLog(formatLogArgs(arguments));
    },
    notify: function (msg) {
      __hostNotify(String(msg === undefined || msg === null ? '' : msg));
    },
    query: encodeQuery,
    http: httpFn,
    storage: {
      get: function (key) {
        var s = __hostStorageGet(String(key));
        return s ? _safeJsonParse(s) : undefined;
      },
      set: function (key, value) {
        var json = value === undefined ? 'null' : JSON.stringify(value);
        __hostStorageSet(String(key), json);
      },
      remove: function (key) {
        __hostStorageRemove(String(key));
      },
      keys: function () {
        return _safeJsonParse(__hostStorageKeys()) || [];
      }
    },
    settings: {
      get: function (key) {
        var s = __hostSettingsGet(String(key));
        return s ? _safeJsonParse(s) : undefined;
      },
      set: function (key, value) {
        var json = value === undefined ? 'null' : JSON.stringify(value);
        __hostSettingsSet(String(key), json);
      },
      getAll: function () {
        return _safeJsonParse(__hostSettingsAll()) || {};
      }
    },
    status: {
      set: function (text) {
        __hostStatusSet(String(text || ''));
      },
      clear: function () {
        __hostStatusSet('');
      },
      get: function () {
        return __hostStatusGet();
      }
    },
    catalog: {
      lookup: function (track) {
        var res = __hostCatalogLookup(JSON.stringify(track || {}));
        return res ? _safeJsonParse(res) : null;
      }
    },
    auth: {
      open: function (opts) {
        if (!__hostCanAuth()) return '';
        var o = (opts && typeof opts === 'object') ? opts : {};
        return __hostAuthOpen(String(o.url || ''), String(o.callback || ''), !!o.hidden);
      }
    },
    work: {
      whenOnline: function () {
        if (!_onlineRequested) {
          _onlineRequested = true;
          __hostWhenOnline();
        } else {
          __hostWhenOnline();
        }
      }
    },
    sources: {
      race: function (hook, query, lanes) {
        var raw = __hostRace(String(hook || 'audio-source'), JSON.stringify(query || {}), JSON.stringify(_asArray(lanes)));
        return raw ? _safeJsonParse(raw) : null;
      }
    },
    ui: {
      refresh: function () {
        __hostUiRefresh();
      }
    },
    page: {
      post: function (payload) {
        __hostPagePost(JSON.stringify(payload || {}));
      }
    },
    util: {
      md5: function (s) { return __hostHash('md5', String(s === undefined || s === null ? '' : s)); },
      sha1: function (s) { return __hostHash('sha1', String(s === undefined || s === null ? '' : s)); },
      sha256: function (s) { return __hostHash('sha256', String(s === undefined || s === null ? '' : s)); },
      hmacSha256: function (key, msg) { return __hostHmacSha256(String(key || ''), String(msg || '')); },
      base64Encode: function (s) { return __hostBase64Encode(String(s === undefined || s === null ? '' : s)); },
      base64Decode: function (s) { return __hostBase64Decode(String(s === undefined || s === null ? '' : s)); },
      sleep: function (ms) { __hostSleep(Number(ms || 0)); }
    },
    provide: function (nameOrMap, fn) {
      if (typeof nameOrMap === 'string' && typeof fn === 'function') {
        _providers[nameOrMap] = fn;
      } else if (nameOrMap && typeof nameOrMap === 'object') {
        var ks = Object.keys(nameOrMap);
        for (var i = 0; i < ks.length; i++) {
          if (typeof nameOrMap[ks[i]] === 'function') _providers[ks[i]] = nameOrMap[ks[i]];
        }
      }
    },
    onProvide: function (name, fn) {
      if (typeof fn === 'function') _providers[name] = fn;
    },
    on: function (eventName, fn) {
      if (typeof fn !== 'function') return;
      var k = String(eventName);
      if (!_listeners[k]) _listeners[k] = [];
      _listeners[k].push(fn);
    },
    off: function (eventName, fn) {
      var k = String(eventName);
      if (!_listeners[k]) return;
      if (!fn) { _listeners[k] = []; return; }
      _listeners[k] = _listeners[k].filter(function (f) { return f !== fn; });
    }
  };

  if (typeof global.btoa !== 'function') {
    global.btoa = function (s) { return __hostBase64EncodeRaw(String(s || '')); };
  }
  if (typeof global.atob !== 'function') {
    global.atob = function (s) { return __hostBase64DecodeRaw(String(s || '')); };
  }
  if (typeof global.console !== 'object' || !global.console) {
    global.console = {};
  }
  global.console.log = myspoti.log;
  global.console.info = myspoti.log;
  global.console.warn = myspoti.log;
  global.console.error = myspoti.log;

  global.myspoti = myspoti;

  global.__myspotiDispatch = function (hook, argJson) {
    var fn = _providers[hook]
      || _providers[String(hook).replace(/-/g, '.')]
      || _providers[String(hook).replace(/\./g, '-')];
    if (typeof fn !== 'function') return '';
    var arg = argJson ? _safeJsonParse(argJson) : undefined;
    var res = fn(arg);
    if (res === undefined || res === null) return '';
    return JSON.stringify(res);
  };

  global.__myspotiEmit = function (eventName, argJson) {
    var list = _listeners[eventName];
    if (!list || !list.length) return;
    var arg = argJson ? _safeJsonParse(argJson) : undefined;
    for (var i = 0; i < list.length; i++) {
      try { list[i](arg); } catch (e) { myspoti.log('listener[' + eventName + '] error: ' + (e && e.message ? e.message : String(e))); }
    }
  };
})(globalThis);
