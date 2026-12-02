(function () {
  if (document.contentType === 'application/pdf' || document.contentType === 'text/pdf') return { pdf: true, title: document.title || '' };
  var seen = 0, limit = 600000;
  var skip = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, OBJECT: 1, EMBED: 1, VIDEO: 1, AUDIO: 1, HEAD: 1 };

  // Whether a person could see this element, and so everything in it.
  function shown(el) {
    if (el.hidden || el.getAttribute('aria-hidden') === 'true' || el.inert) return false;
    var s = getComputedStyle(el);
    if (s.display === 'none' || s.visibility === 'hidden' || s.visibility === 'collapse') return false;
    if (parseFloat(s.opacity) < 0.05 || s.contentVisibility === 'hidden') return false;
    if (parseFloat(s.fontSize) < 4) return false;
    // Clipped away to nothing: the "for screen readers only" trick.
    if ((s.clip && s.clip.indexOf('rect(0') === 0) || /circle\(0/.test(s.clipPath || '')) return false;
    var inset = /inset\((\d+)%/.exec(s.clipPath || '');
    if (inset && +inset[1] >= 50) return false;
    // Faded out by a filter, or its text pushed far off to the side.
    var faded = /opacity\(([\d.]+)(%?)\)/.exec(s.filter || '');
    if (faded && +faded[1] / (faded[2] ? 100 : 1) < 0.05) return false;
    if (parseFloat(s.textIndent) < -500) return false;
    var r = el.getBoundingClientRect();
    var tag = (el.tagName || '').toUpperCase();
    if (r.width < 1 && r.height < 1 && s.overflow !== 'visible' && tag !== 'TR' && tag !== 'CONTENTS' && s.display !== 'contents') return false;
    return true;
  }

  function prose(el) {
    var paragraphs = el.querySelectorAll('p');
    if (paragraphs.length < 2) return 0;
    var letters = 0;
    for (var i = 0; i < paragraphs.length; i++) letters += (paragraphs[i].textContent || '').length;
    if (letters < 400) return 0;
    return letters / (1 + el.querySelectorAll('a').length * 14);
  }
  function article() {
    var candidates = document.querySelectorAll('article, main, [role="main"], .post, .entry, .article, .content, #content, div, section');
    var top = null, mark = 0;
    for (var i = 0; i < candidates.length && i < 5000; i++) {
      var score = prose(candidates[i]);
      if (score > mark) { mark = score; top = candidates[i]; }
    }
    return top;
  }

  // What is around the words rather than part of them: navigation, the
  // foot of the page, asides, and an encyclopedia's reference lists and
  // boxes of links — which would take the place of the article's end.
  var clutter = 'nav, footer, aside, [role="navigation"], [role="contentinfo"], [role="complementary"], [role="banner"], ' +
    '[data-testid="sidebarColumn"], [data-testid="BottomBar"], [data-testid="tweetTextarea_0"], ' +
    '.reflist, .references, .mw-references-wrap, .refbegin, .navbox, .vertical-navbox, .catlinks, #references';

  // Colours, for text written in the colour of what is behind it.
  function rgb(value) {
    var m = /^rgba?\(([\d.]+),\s*([\d.]+),\s*([\d.]+)(?:,\s*([\d.]+))?\)/.exec(value || '');
    return m ? { r: +m[1], g: +m[2], b: +m[3], a: m[4] === undefined ? 1 : +m[4] } : null;
  }
  function light(c) {
    function one(v) { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); }
    return 0.2126 * one(c.r) + 0.7152 * one(c.g) + 0.0722 * one(c.b);
  }
  function unreadable(color, behind) {
    var c = rgb(color);
    if (!c) return false;
    if (c.a < 0.15) return true;
    if (!behind) return false;
    var a = light(c), b = light(behind);
    return (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05) < 1.25;
  }

  var out = [], links = [], root = null, skipSel = null, skipNode = null, expandLinks = false;
  var sensitiveParams = {
    token: 1, access_token: 1, id_token: 1, refresh_token: 1, auth: 1, authorization: 1,
    code: 1, state: 1, sig: 1, signature: 1, key: 1, api_key: 1, apikey: 1, secret: 1,
    password: 1, passwd: 1, pwd: 1, session: 1, session_id: 1, sid: 1, jwt: 1,
    'x-amz-signature': 1, 'x-amz-credential': 1, 'x-amz-security-token': 1,
    'x-goog-signature': 1, 'x-goog-credential': 1
  };
  function safeHref(raw) {
    try {
      var u = new URL(raw);
      if (u.protocol !== 'http:' && u.protocol !== 'https:') return '';
      u.username = '';
      u.password = '';
      u.hash = '';
      var drop = [];
      u.searchParams.forEach(function (_, k) {
        if (sensitiveParams[k.toLowerCase()]) drop.push(k);
      });
      for (var i = 0; i < drop.length; i++) u.searchParams.delete(drop[i]);
      return u.toString();
    } catch (e) {
      return '';
    }
  }
  function walk(node, behind, alpha) {
    if (seen++ > limit) return;
    if (node.nodeType === 3) {
      var raw = node.nodeValue || '';
      var pe = node.parentElement;
      if (!pe) { var tn = raw.replace(/\s+/g, ' '); if (tn.trim()) out.push(tn); return; }
      var ps = getComputedStyle(pe);
      var ws = ps.whiteSpace || '';
      var preserve = ws === 'pre' || ws === 'pre-wrap' || ws === 'pre-line';
      var t = preserve ? raw.replace(/\r\n?/g, '\n').replace(/[ \t]+/g, ' ') : raw.replace(/\s+/g, ' ');
      var fill = rgb(ps.webkitTextFillColor);
      if ((t.trim() || (preserve && t.indexOf('\n') !== -1)) && !unreadable(ps.color, behind) && !(fill && fill.a < 0.15)) out.push(t);
      return;
    }
    if (node.nodeType !== 1) return;
    var tag = (node.tagName || '').toUpperCase();
    if (skip[tag]) return;
    if (tag === 'BR') { out.push('\n'); return; }
    if (node !== root && node.matches && node.matches(clutter)) return;
    if (skipNode && node === skipNode) return;
    if (skipSel && node !== root && node.matches && node.matches(skipSel)) return;
    if (!shown(node)) return;
    if (tag === 'INPUT') {
      var tp = (node.type || 'text').toLowerCase();
      if (tp !== 'password' && tp !== 'hidden') {
        var iv = (tp === 'search' ? (node.value || '') : (node.value || node.placeholder || '')).trim();
        if (iv) out.push(' ' + iv + ' ');
      }
      return;
    }
    if (tag === 'TEXTAREA') {
      var tv = (node.value || node.placeholder || '').trim();
      if (tv) out.push('\n' + tv + '\n');
      return;
    }
    if (tag === 'SELECT') {
      var opt = node.selectedOptions && node.selectedOptions[0];
      var sv = (opt ? opt.textContent : node.value || '').trim();
      if (sv) out.push(' ' + sv + ' ');
      return;
    }
    if (tag === 'IMG' || tag === 'CANVAS') {
      var alt = (node.getAttribute('alt') || node.getAttribute('aria-label') || '').trim();
      if (alt) out.push(' [' + alt + '] ');
      return;
    }
    if (tag === 'IFRAME' || tag === 'FRAME') {
      try {
        if (node.contentDocument && node.contentDocument.body) walk(node.contentDocument.body, null, alpha);
      } catch (e) {}
      return;
    }
    var s = getComputedStyle(node);
    if (s.backgroundImage && s.backgroundImage !== 'none') behind = null;
    else { var bg = rgb(s.backgroundColor); if (bg && bg.a > 0.85) behind = bg; }
    var block = !/^inline/.test(s.display);
    if (block) out.push('\n');
    alpha = alpha * (parseFloat(s.opacity) || 0);
    if (alpha < 0.05) return;
    var beforeA = (expandLinks && tag === 'A' && /^https?:/.test(node.href || '')) ? out.length : -1;
    if (node.shadowRoot) {
      for (var sc = node.shadowRoot.firstChild; sc; sc = sc.nextSibling) walk(sc, behind, alpha);
    }
    for (var c = node.firstChild; c; c = c.nextSibling) walk(c, behind, alpha);
    if (beforeA >= 0) {
      var aText = (node.textContent || '').trim();
      var emitted = out.slice(beforeA).join('').trim();
      if (aText.indexOf('\u2026') !== -1 || aText.indexOf('...') !== -1) {
        var href = safeHref(node.href);
        if (href && emitted.indexOf(href) === -1) out.push(' (' + href + ')');
      }
    }
    if (block) out.push('\n');
  }

  function groundOf(el) {
    for (var up = el; up && up.nodeType === 1; up = up.parentElement) {
      var us = getComputedStyle(up);
      if (us.backgroundImage && us.backgroundImage !== 'none') return null;
      var painted = rgb(us.backgroundColor);
      if (painted && painted.a > 0.85) return painted;
    }
    return null;
  }
  function isVisibleTree(el) {
    for (var up = el; up && up.nodeType === 1; up = up.parentElement) {
      if (!shown(up)) return false;
    }
    return true;
  }
  function addLinks(nodes, dest, seenUrl, skipClutter) {
    for (var i = 0; i < nodes.length && dest.length < 400; i++) {
      var a = nodes[i];
      var href = a.href || '';
      if (!/^https?:/.test(href) || seenUrl[href]) continue;
      if (skipClutter && a.closest && a.closest(clutter)) continue;
      if (!isVisibleTree(a)) continue;
      seenUrl[href] = 1;
      dest.push(href);
    }
  }
  function extractFrom(start, opts) {
    out = [];
    seen = 0;
    root = start;
    skipSel = (opts && opts.skipSel) || null;
    skipNode = (opts && opts.skipNode) || null;
    expandLinks = !!(opts && opts.expand);
    walk(start, groundOf(start), 1);
    skipSel = null;
    skipNode = null;
    expandLinks = false;
    return out.join('').replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
  }

  function isPromotedTweet(el) {
    if (el.querySelector('[data-testid="placementTracking"]')) return true;
    if (!el.querySelector('time')) {
      var spans = el.querySelectorAll('span');
      for (var i = 0; i < spans.length; i++) {
        var st = (spans[i].textContent || '').trim();
        if (st === 'Ad' || st === 'Promoted') return true;
      }
    }
    return false;
  }
  function extractX() {
    var host = (typeof location !== 'undefined' && location && location.hostname) || '';
    if (!/(^|\.)(x|twitter)\.com$/i.test(host) && !document.querySelector('[data-testid="tweetText"], [data-testid="twitterArticleReadView"]')) {
      return null;
    }
    var artViews = document.querySelectorAll('[data-testid="twitterArticleReadView"]');
    for (var av = 0; av < artViews.length; av++) {
      var view = artViews[av];
      if (!isVisibleTree(view) || (view.closest && view.closest(clutter))) continue;
      var artText = extractFrom(view, { expand: true });
      if (artText) {
        var artLinks = [];
        addLinks(view.querySelectorAll('a[href]'), artLinks, Object.create(null), true);
        return { kind: 'x_thread', title: document.title || '', text: artText, links: artLinks };
      }
    }
    var articles = document.querySelectorAll('article[data-testid="tweet"]');
    if (!articles.length) return null;
    var posts = [], xLinks = [], xSeen = Object.create(null), idx = 0;
    for (var i = 0; i < articles.length; i++) {
      var tweet = articles[i];
      if (tweet.parentElement && tweet.parentElement.closest('article[data-testid="tweet"]')) continue;
      if ((tweet.closest && tweet.closest(clutter)) || !isVisibleTree(tweet) || isPromotedTweet(tweet)) continue;
      var texts = tweet.querySelectorAll('[data-testid="tweetText"]');
      var mainTextEl = null, quoteTextEl = null, quoteCard = null, quoted = '';
      if (texts.length >= 2) {
        mainTextEl = texts[0];
        quoteTextEl = texts[1];
        var qc = quoteTextEl.closest('[role="link"]');
        if (qc && qc !== tweet && (qc.tagName || '').toUpperCase() !== 'A' && tweet.contains(qc)) quoteCard = qc;
      } else if (texts.length === 1) {
        var qWrap = texts[0].closest('[role="link"]');
        if (qWrap && qWrap !== tweet && (qWrap.tagName || '').toUpperCase() !== 'A' && tweet.contains(qWrap)) {
          quoteTextEl = texts[0];
          quoteCard = qWrap;
        } else {
          mainTextEl = texts[0];
        }
      }
      if (!quoteCard && !quoteTextEl) {
        var roleLinks = tweet.querySelectorAll('[role="link"]');
        for (var r = 0; r < roleLinks.length; r++) {
          var rl = roleLinks[r];
          if ((rl.tagName || '').toUpperCase() === 'A') continue;
          if (rl.closest('[data-testid="User-Name"], [role="group"]')) continue;
          if (mainTextEl && (rl.contains(mainTextEl) || mainTextEl.contains(rl))) continue;
          if (!isVisibleTree(rl)) continue;
          var qCand = extractFrom(rl, { expand: true, skipSel: '[role="group"], [data-testid="caret"]' });
          if (qCand) { quoteCard = rl; quoted = qCand; break; }
        }
      }
      var userEl = tweet.querySelector('[data-testid="User-Name"]');
      if (userEl && quoteCard && quoteCard.contains(userEl)) userEl = null;
      var author = userEl ? extractFrom(userEl).replace(/\s+/g, ' ').trim() : '';
      var timeEl = tweet.querySelector('time[datetime]') || tweet.querySelector('time');
      if (timeEl && quoteCard && quoteCard.contains(timeEl)) timeEl = null;
      var ts = timeEl ? (timeEl.getAttribute('datetime') || (timeEl.textContent || '').trim()) : '';
      var body = mainTextEl
        ? extractFrom(mainTextEl, { expand: true })
        : extractFrom(tweet, { expand: true, skipSel: '[role="group"], [data-testid="User-Name"], [data-testid="caret"]', skipNode: quoteCard });
      if (quoteTextEl) {
        var qUserEl = quoteCard ? quoteCard.querySelector('[data-testid="User-Name"]') : null;
        var qAuthor = qUserEl ? extractFrom(qUserEl).replace(/\s+/g, ' ').trim() : '';
        var qBody = extractFrom(quoteTextEl, { expand: true });
        if (qBody) quoted = (qAuthor ? qAuthor + ': ' : '') + qBody;
      }
      var parts = [];
      if (body) parts.push(body);
      if (quoted) parts.push('> Quoted: ' + quoted.replace(/\n/g, '\n> '));
      if (!parts.length) continue;
      idx++;
      var head = '--- Post ' + idx + ': ' + (author || 'Unknown') + (ts ? ' (' + ts + ')' : '') + ' ---';
      posts.push(head + '\n' + parts.join('\n\n'));
      addLinks(tweet.querySelectorAll('a[href]'), xLinks, xSeen, true);
    }
    if (!posts.length) return null;
    return { kind: 'x_thread', title: document.title || '', text: posts.join('\n\n'), links: xLinks };
  }

  var xRes = extractX();
  if (xRes && xRes.text) return xRes;

  var art = article();
  var startRoot = art || document.body;
  if (!startRoot) return null;
  addLinks(document.links, links, Object.create(null), true);
  var heading = document.querySelector('h1');
  var text = extractFrom(startRoot);
  if (art && document.body && art !== document.body) {
    var bodyLen = (document.body.innerText || '').trim().length;
    if (text.length < 1200 || (bodyLen > 0 && text.length * 2 < bodyLen)) {
      text = extractFrom(document.body);
    }
  }
  return { kind: 'html', title: document.title || (heading && heading.textContent.trim()) || '', text: text, links: links };
})();