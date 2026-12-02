'use strict';

/**
 * Player for http://HOST:8080/?key=STREAM_KEY
 *
 * The stream key is never stored in the page itself; it comes from the viewer's
 * URL and is only used to build the HLS request in this browser tab.
 */
(function () {
  var video = document.getElementById('video');
  var overlay = document.getElementById('overlay');
  var spinner = document.getElementById('spinner');
  var overlayTitle = document.getElementById('overlayTitle');
  var overlayText = document.getElementById('overlayText');
  var overlayError = document.getElementById('overlayError');
  var keyForm = document.getElementById('keyForm');
  var keyInput = document.getElementById('keyInput');
  var passForm = document.getElementById('passForm');
  var passInput = document.getElementById('passInput');
  var statusBadge = document.getElementById('status');
  var statusText = document.getElementById('statusText');
  var modeBadge = document.getElementById('modeBadge');
  var modeText = document.getElementById('modeText');
  var engineLabel = document.getElementById('engine');
  var linkLine = document.getElementById('linkLine');
  var linkText = document.getElementById('linkText');

  var params = new URLSearchParams(window.location.search);
  var streamKey = (params.get('key') || '').trim();
  var hls = null;
  var pollTimer = null;
  var retryTimer = null;
  var retries = 0;
  var starting = false;

  function setStatus(state, text) {
    statusBadge.setAttribute('data-state', state);
    statusText.textContent = text;
  }

  function showOverlay(title, text, opts) {
    var options = opts || {};
    overlay.hidden = false;
    overlayTitle.textContent = title || '';
    overlayText.textContent = text || '';
    overlayTitle.hidden = !title;
    overlayText.hidden = !text;
    spinner.hidden = options.spinner === false;
    keyForm.hidden = !options.askKey;
    passForm.hidden = !options.askPassword;
    overlayError.textContent = options.error || '';
    if (options.askKey) setTimeout(function () { keyInput.focus(); }, 50);
    if (options.askPassword) setTimeout(function () { passInput.focus(); }, 50);
  }

  function hideOverlay() {
    overlay.hidden = true;
    overlayError.textContent = '';
  }

  function hlsUrl() {
    return '/hls/' + encodeURIComponent(streamKey) + '.m3u8';
  }

  function destroyPlayer() {
    if (hls) {
      try { hls.destroy(); } catch (e) { /* already gone */ }
      hls = null;
    }
    if (retryTimer) { clearTimeout(retryTimer); retryTimer = null; }
  }

  function scheduleRetry() {
    if (retryTimer) return;
    var delay = Math.min(1000 + retries * 1000, 6000);
    retries += 1;
    showOverlay('اتصال دوباره', 'تلاش مجدد تا ' + Math.round(delay / 1000) + ' ثانیه دیگر…');
    setStatus('wait', 'اتصال مجدد');
    retryTimer = setTimeout(function () {
      retryTimer = null;
      startPlayer();
    }, delay);
  }

  function startPlayer() {
    if (!streamKey || starting) return;
    starting = true;
    destroyPlayer();

    var nativeHls = video.canPlayType('application/vnd.apple.mpegurl') !== '';

    if (window.Hls && window.Hls.isSupported()) {
      engineLabel.textContent = 'hls.js';
      modeText.textContent = 'HLS';
      modeBadge.hidden = false;
      hls = new window.Hls({
        lowLatencyMode: true,
        liveSyncDurationCount: 2,
        liveMaxLatencyDurationCount: 6,
        maxBufferLength: 5,
        backBufferLength: 10,
        manifestLoadingMaxRetry: 20,
        manifestLoadingRetryDelay: 500,
        levelLoadingMaxRetry: 10,
        fragLoadingMaxRetry: 10
      });

      hls.on(window.Hls.Events.MEDIA_ATTACHED, function () {
        hls.loadSource(hlsUrl());
      });

      hls.on(window.Hls.Events.MANIFEST_PARSED, function () {
        retries = 0;
        starting = false;
        play();
      });

      hls.on(window.Hls.Events.LEVEL_LOADED, function () {
        setStatus('live', 'پخش زنده');
      });

      hls.on(window.Hls.Events.ERROR, function (event, data) {
        if (!data || !data.fatal) return;
        if (data.type === window.Hls.ErrorTypes.NETWORK_ERROR) {
          hls.startLoad();
          return;
        }
        if (data.type === window.Hls.ErrorTypes.MEDIA_ERROR) {
          hls.recoverMediaError();
          return;
        }
        starting = false;
        destroyPlayer();
        showOverlay('پخش قطع شد', 'اتاق پخش در دسترس نیست.', { spinner: true });
        scheduleRetry();
      });

      hls.attachMedia(video);
    } else if (nativeHls) {
      engineLabel.textContent = 'پخش بومی مرورگر';
      modeText.textContent = 'HLS';
      modeBadge.hidden = false;
      video.src = hlsUrl();
      starting = false;
      play();
    } else {
      starting = false;
      showOverlay('مرورگر پشتیبانی نمی‌کند', 'این مرورگر امکان پخش HLS ندارد. از Chrome، Edge، Firefox یا Safari جدید استفاده کنید.', {
        spinner: false
      });
      setStatus('error', 'پشتیبانی نمی‌شود');
    }
  }

  function play() {
    var attempt = video.play();
    if (attempt && typeof attempt.catch === 'function') {
      attempt.catch(function () {
        showOverlay('برای شروع کلیک کنید', 'مرورگر پخش خودکار را محدود کرده است.', { spinner: false });
        setStatus('wait', 'آماده پخش');
      });
    }
  }

  video.addEventListener('playing', function () {
    hideOverlay();
    setStatus('live', 'پخش زنده');
  });

  video.addEventListener('waiting', function () {
    setStatus('wait', 'در حال بارگذاری');
  });

  video.addEventListener('stalled', function () {
    setStatus('wait', 'شبکه کند است');
  });

  video.addEventListener('pause', function () {
    if (!video.ended) setStatus('wait', 'متوقف شده');
  });

  video.addEventListener('error', function () {
    if (!streamKey) return;
    destroyPlayer();
    scheduleRetry();
  });

  overlay.addEventListener('click', function (evt) {
    if (evt.target.closest('form')) return;
    if (!video.paused) return;
    if (!streamKey) return;
    play();
  });

  keyForm.addEventListener('submit', function (evt) {
    evt.preventDefault();
    var value = keyInput.value.trim();
    if (!value) return;
    streamKey = value;
    var url = new URL(window.location.href);
    url.searchParams.set('key', value);
    window.history.replaceState(null, '', url.pathname + url.search);
    retries = 0;
    showOverlay('در حال اتصال', 'اتصال به پخش زنده…');
    checkStatus();
  });

  passForm.addEventListener('submit', function (evt) {
    evt.preventDefault();
    var password = passInput.value;
    if (!password) return;
    overlayError.textContent = '';
    fetch('/api/viewer/login', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ password: password })
    })
      .then(function (res) {
        if (!res.ok) throw new Error('رمز نادرست است.');
        passInput.value = '';
        hideOverlay();
        startPlayer();
      })
      .catch(function (err) {
        overlayError.textContent = err.message;
      });
  });

  function checkStatus() {
    if (!streamKey) {
      showOverlay('آدرس پخش', 'برای تماشا، کلید پخش یا آدرس کامل پخش را وارد کنید.', {
        spinner: false,
        askKey: true
      });
      setStatus('wait', 'بدون کلید');
      return Promise.resolve();
    }

    linkLine.hidden = false;
    linkText.textContent = window.location.origin + hlsUrl();

    return fetch('/api/status?key=' + encodeURIComponent(streamKey), { cache: 'no-store' })
      .then(function (res) { return res.json(); })
      .then(function (data) {
        if (data.passwordRequired && !data.authorized) {
          showOverlay('ورود تماشاگر', 'برای تماشای این پخش رمز لازم است.', {
            spinner: false,
            askPassword: true
          });
          setStatus('wait', 'نیاز به رمز');
          destroyPlayer();
          return;
        }

        if (!data.live) {
          setStatus('wait', 'در انتظار شروع پخش');
          showOverlay('پخش زنده فعال نیست', 'به‌محض شروع پخش توسط فرستنده، تصویر به‌صورت خودکار نمایش داده می‌شود.', {
            spinner: true
          });
          destroyPlayer();
          return;
        }

        // Playback segments are produced on demand, so the player must start as
        // soon as the publisher is live; the first playlist request wakes the
        // muxer and hls.js retries until the playlist appears.
        if (!video.currentSrc && !hls) {
          showOverlay('در حال اتصال', 'اتصال به پخش زنده…');
          startPlayer();
        }
      })
      .catch(function () {
        setStatus('error', 'سرور در دسترس نیست');
        showOverlay('سرور در دسترس نیست', 'اتصال به سرور پخش برقرار نشد؛ شبکه یا فایروال را بررسی کنید.', {
          spinner: false
        });
      })
      .then(function () {
        // Always poll: a stream that stops mid-playback leaves the <video>
        // element buffering instead of firing an error, so the server is the
        // only reliable source of truth about whether the source is still live.
        if (!pollTimer) {
          pollTimer = setInterval(checkStatus, 5000);
        }
      });
  }

  window.addEventListener('beforeunload', destroyPlayer);
  checkStatus();
})();
