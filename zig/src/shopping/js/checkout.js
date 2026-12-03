(function () {
  'use strict';
  if (window.__keaShopping) return;

  var SENSITIVE_AC_RE = /cc-|credit|card|one-time-code|password|postal|zip|street|address|email|tel|given-name|family-name|bday|sex|country|org/i;
  var SENSITIVE_TEXT_RE = /\b(card|cc|cvv\d?|cvc\d?|csc|expir\w*|exp\s*date|otp|2fa|mfa|passcode|password|pin|ssn|social\s*security|zip|postal|post[\s_-]*code|postcode|sort[\s_-]*code|country[\s_-]*code|area[\s_-]*code|bank[\s_-]*code|tax[\s_-]*code|access[\s_-]*code|gate[\s_-]*code|routing[\s_-]*code|swift[\s_-]*code|branch[\s_-]*code|vat[\s_-]*code|ein|tin|dob|birth\w*|address|street|apt|suite|city|state|province|email|e-mail|phone|mobile|telephone|routing|iban|swift|account\s*num\w*|security\s*code|verification\s*code|auth\s*code|sms\s*code|gift\s*card\s*pin|first\s*name|last\s*name|full\s*name)\b/i;
  var PROMO_INPUT_RE = /\b(promo|coupon|discount|voucher|offer\s*code|promo\s*code|discount\s*code|coupon\s*code|referral\s*code|gift\s*code|redemption\s*code)\b/i;
  var PROMO_CTX_RE = /\b(promo|coupon|discount|voucher|offer\s*code|gift\s*code|referral\s*code)\b/i;
  var AUTH_CTX_RE = /\b(verification|two[\s-]?factor|2fa|otp|sms|security\s*code|auth\s*code)\b/i;
  var TOGGLE_RE = /(have\s+a|add|enter|apply|use)\s+(a\s+)?(promo|coupon|discount|voucher|offer)\s*(code)?/i;
  var DANGER_BTN_RE = /\b(place\s*order|pay|pay\s*now|buy|buy\s*now|purchase|checkout|check\s*out|complete\s*order|complete\s*purchase|confirm\s*order|confirm|authorize|submit\s*order|submit(?![\s_-]+(?:code|promo|coupon|discount|voucher)\b)|continue|next|proceed|subscribe|donate|save\s*card|express\s*checkout|apple\s*pay|paypal|shop\s*pay|google\s*pay|klarna)\b/i;
  var APPLY_BTN_RE = /^(apply|redeem|add|use|ok|go)(\s+(code|promo|coupon|discount|voucher))?$|^submit\s+(code|promo|coupon|discount|voucher)$/i;
  var REMOVE_BTN_RE = /^(remove|clear|delete|cancel|x|\u00d7)(\s+(code|promo|coupon|discount))?$/i;
  var CART_ITEM_RE = /\b(cart[\s_-]*item|line[\s_-]*item|product[\s_-]*row|order[\s_-]*item)\b/i;
  var PROMO_CHIP_RE = /\b(promo|coupon|discount|voucher|code)\b/i;
  var SAFE_LABEL_RE = /(?:\b\d{1,2}%\s*off|(?:\$|\u20ac|\u00a3)\s*\d+(?:\.\d{2})?\s*off|\bfree\s+shipping)\b/i;
  var PAYMENT_IFRAME_SEL = 'iframe[src*="stripe" i], iframe[src*="braintree" i], iframe[src*="adyen" i], iframe[src*="paypal" i], iframe[src*="checkout" i], iframe[src*="card" i], iframe[src*="pay" i], iframe[title*="card" i], iframe[title*="payment" i], iframe[title*="credit" i], iframe[title*="cvv" i], iframe[title*="expir" i]';
  var SUBTOTAL_RE = /\b(sub\s*-?\s*total|items?\s*total|merchandise|bag\s*total|cart\s*total)\b/i;
  var TOTAL_STRONG_RE = /\b(order\s*total|estimated\s*total|grand\s*total|total\s*due|amount\s*due|you\s*pay)\b/i;
  var TOTAL_RE = /\b(order\s*total|estimated\s*total|grand\s*total|total\s*due|amount\s*due|you\s*pay|total)\b/i;
  var DISCOUNT_RE = /\b(discount|promo|coupon|savings?|you\s*save)\b/i;
  var BANNER_NOISE_RE = /\b(use\s+code|enter\s+code|apply\s+code|orders?\s+over|spend\s+|minimum\s+)\b/i;
  var PAGE_CODE_RE = /(?:use\s+|enter\s+|apply\s+)?(?:promo|coupon|discount|voucher|offer)?\s*code[\s:'"#\-\u2013\u2014]+([A-Za-z0-9._-]{3,24})\b/gi;
  var BAD_CODE_PREFIX_RE = /(?:zip|postal|security|verif\w*|auth\w*|sms|otp|area|country|sort|swift|pass|error|status)\s*$/i;
  var URL_CUE_RE = /cart|checkout|bag|basket|order|pay|billing/i;
  var REJECT_RE = /invalid|expired|not\s+valid|does\s+not\s+exist|not\s+found|not\s+applicable|not\s+eligible|minimum|cannot\s+be\s+applied|already\s+used|wrong\s+code|try\s+again|doesn['\u2019]t\s+work|no\s+longer/i;
  var APPLY_STATUS_RE = /applied|saved|discount\s+added|code\s+accepted|success/i;
  var PRICE_RE = /(\(\s*|[-−]\s*)?(\bUS\$|\bCA\$|\bAU\$|\bA\$|\bCHF\b|\bUSD\b|\bEUR\b|\bGBP\b|\bCAD\b|\bAUD\b|\bJPY\b|\bINR\b|[\$\u20ac\u00a3\u00a5\u20b9])\s*(\d{1,3}(?:[.,\s\u00a0]\d{3})+(?:[.,]\d{1,2})?|\d+(?:[.,]\d{1,2})?)(?!\d)\s*(\))?|(\(\s*|[-−]\s*)?(\d{1,3}(?:[.,\s\u00a0]\d{3})+(?:[.,]\d{1,2})?|\d+(?:[.,]\d{1,2})?)(?!\d)\s*(\bCHF\b|\bUSD\b|\bEUR\b|\bGBP\b|\bCAD\b|\bAUD\b|\bJPY\b|\bINR\b|[\u20ac\u00a3\u00a5\u20b9])\s*(\))?/gi;
  var STOP_WORDS = {
    CODE: 1, PROMO: 1, COUPON: 1, DISCOUNT: 1, OFFER: 1, APPLY: 1, HERE: 1, TODAY: 1,
    CHECKOUT: 1, CART: 1, SHIPPING: 1, INVALID: 1, EXPIRED: 1, REQUIRED: 1, ENTER: 1,
    NONE: 1, NULL: 1, HTTP: 1, HTTPS: 1, FOR: 1, THE: 1, AND: 1, WITH: 1, OFF: 1,
    NOW: 1, SAVE: 1, FREE: 1, ONLY: 1, VALID: 1, ORDER: 1, ORDERS: 1, BELOW: 1,
    ABOVE: 1, VOUCHER: 1, GIFT: 1, CARD: 1, EMAIL: 1, PHONE: 1, NUMBER: 1
  };
  var SKIP_TAGS = { INPUT: 1, TEXTAREA: 1, SELECT: 1, OPTION: 1, SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, SVG: 1 };

  function normText(s) { return (s || '').replace(/\s+/g, ' ').trim(); }
  function tokenize(s) {
    return (s || '').replace(/([a-z])([A-Z])/g, '$1 $2').replace(/[_-]+/g, ' ').replace(/\s+/g, ' ').toLowerCase();
  }
  function matchesEither(re, s) { return !!s && (re.test(s) || re.test(tokenize(s))); }

  function isVisible(el) {
    if (!el || el.nodeType !== 1 || el.hidden) return false;
    var cs = window.getComputedStyle(el);
    if (!cs || cs.display === 'none' || cs.visibility === 'hidden' || cs.visibility === 'collapse') return false;
    if (parseFloat(cs.opacity) === 0) return false;
    var r = el.getBoundingClientRect();
    return r.width > 0 && r.height > 0 && !(r.width <= 1 && r.height <= 1 && cs.overflow === 'hidden');
  }

  function visibleText(el, limit) {
    var max = limit || 400, out = '';
    function walk(node, depth) {
      if (!node || out.length > max || depth > 8) return;
      if (node.nodeType === 3) { out += node.nodeValue || ''; return; }
      if (node.nodeType !== 1 || SKIP_TAGS[node.tagName] || node.hidden) return;
      for (var c = node.firstChild; c && out.length <= max; c = c.nextSibling) {
        walk(c, depth + 1);
        if (c.nodeType === 1) out += ' ';
      }
    }
    walk(el, 0);
    return normText(out);
  }

  function labelTextFor(el) {
    var parts = [];
    if (el.labels && el.labels.length) {
      for (var i = 0; i < el.labels.length; i++) parts.push(visibleText(el.labels[i], 120));
    } else {
      var wrap = el.closest && el.closest('label');
      if (wrap) parts.push(visibleText(wrap, 120));
      if (el.id) {
        var lbls = document.getElementsByTagName('label');
        for (var k = 0; k < lbls.length; k++) {
          if (lbls[k].htmlFor === el.id) parts.push(visibleText(lbls[k], 120));
        }
      }
    }
    var lb = el.getAttribute('aria-labelledby');
    if (lb) {
      var ids = lb.split(/\s+/);
      for (var j = 0; j < ids.length; j++) {
        var ref = ids[j] && document.getElementById(ids[j]);
        if (ref) parts.push(visibleText(ref, 120));
      }
    }
    return normText(parts.join(' '));
  }

  function dataAttrText(el) {
    var parts = [];
    if (!el.attributes) return '';
    for (var i = 0; i < el.attributes.length; i++) {
      var a = el.attributes[i];
      if (a.name.indexOf('data-') === 0) parts.push(a.name + ' ' + a.value);
    }
    return parts.join(' ');
  }

  function isSensitiveInput(el) {
    if (!el || (el.tagName || '').toLowerCase() !== 'input') return true;
    if (el.disabled || el.readOnly || !isVisible(el)) return true;
    var rawType = (el.getAttribute('type') || '').toLowerCase().trim();
    var propType = (el.type || '').toLowerCase().trim();
    if ((rawType !== '' && rawType !== 'text' && rawType !== 'search') ||
        (propType !== '' && propType !== 'text' && propType !== 'search')) return true;
    if (SENSITIVE_AC_RE.test((el.getAttribute('autocomplete') || '').toLowerCase())) return true;
    var meta = [el.name, el.id, el.placeholder, el.getAttribute('aria-label'), el.title, dataAttrText(el), labelTextFor(el)].join(' ');
    return matchesEither(SENSITIVE_TEXT_RE, meta);
  }

  function isDangerousButton(el) {
    if (!el) return true;
    var parts = [
      el.tagName === 'INPUT' ? (el.value || '') : visibleText(el, 120),
      el.getAttribute('aria-label'), el.name, el.id, el.getAttribute('title')
    ].join(' ');
    return matchesEither(DANGER_BTN_RE, parts);
  }

  function buttonLabel(el) {
    if (el.tagName === 'INPUT') return normText(el.value || el.getAttribute('aria-label') || '');
    return normText(visibleText(el, 80) || el.getAttribute('aria-label') || '');
  }

  function findPromoInput() {
    var inputs = document.querySelectorAll('input'), fallback = null;
    for (var i = 0; i < inputs.length; i++) {
      var el = inputs[i];
      if (isSensitiveInput(el)) continue;
      var lbl = labelTextFor(el);
      var meta = [el.name, el.id, el.placeholder, el.getAttribute('aria-label'), dataAttrText(el), lbl].join(' ');
      if (matchesEither(PROMO_INPUT_RE, meta)) return el;
      if (!fallback && matchesEither(/\bcode\b/i, meta)) {
        var ctx = lbl, p = el.parentElement;
        for (var d = 0; d < 3 && p && p !== document.body && p !== document.documentElement; d++, p = p.parentElement) {
          ctx += ' ' + visibleText(p, 260);
        }
        if (el.form) ctx += ' ' + (el.form.id || '') + ' ' + (el.form.name || '') + ' ' + (el.form.className || '');
        if (matchesEither(PROMO_CTX_RE, ctx) && !matchesEither(AUTH_CTX_RE, ctx)) fallback = el;
      }
    }
    return fallback;
  }

  function isSafeAnchor(el) {
    if (!el || el.tagName !== 'A') return true;
    var href = (el.getAttribute('href') || '').trim();
    return !href || href.charAt(0) === '#' || /^javascript:/i.test(href);
  }

  function findRevealToggle() {
    var els = document.querySelectorAll('button, a, summary, [role="button"]');
    for (var i = 0; i < els.length; i++) {
      var el = els[i];
      if (!isVisible(el) || el.disabled || el.getAttribute('aria-disabled') === 'true') continue;
      if (!isSafeAnchor(el) || isDangerousButton(el)) continue;
      var txt = buttonLabel(el);
      if (txt && txt.length <= 80 && TOGGLE_RE.test(txt)) return el;
    }
    return null;
  }

  function containerHasPaymentRisk(box, promoInput) {
    if (box.querySelector && box.querySelector(PAYMENT_IFRAME_SEL)) return true;
    var btns = box.querySelectorAll('button, input[type="button"], input[type="submit"], [role="button"]');
    for (var i = 0; i < btns.length; i++) {
      if (isVisible(btns[i]) && isDangerousButton(btns[i])) return true;
    }
    var inputs = box.querySelectorAll('input'), otherSensitive = 0;
    for (var j = 0; j < inputs.length; j++) {
      var inp = inputs[j];
      if (inp === promoInput) continue;
      var t = (inp.getAttribute('type') || inp.type || '').toLowerCase();
      if (t === 'hidden' || t === 'button' || t === 'submit') continue;
      if (isVisible(inp) && isSensitiveInput(inp) && ++otherSensitive >= 2) return true;
    }
    return false;
  }

  function formHasPaymentRisk(form, promoInput) {
    if (!form) return false;
    if (form.querySelector && form.querySelector(PAYMENT_IFRAME_SEL)) return true;
    var btns = form.querySelectorAll('button, input[type="button"], input[type="submit"], [role="button"]');
    for (var b = 0; b < btns.length; b++) {
      if (isVisible(btns[b]) && isDangerousButton(btns[b])) return true;
    }
    var inputs = form.querySelectorAll('input');
    for (var i = 0; i < inputs.length; i++) {
      var inp = inputs[i];
      if (inp === promoInput) continue;
      var t = (inp.getAttribute('type') || inp.type || '').toLowerCase();
      if (t === 'hidden' || t === 'button' || t === 'submit') continue;
      if (isVisible(inp) && isSensitiveInput(inp)) return true;
    }
    return false;
  }

  function walkPromoContainers(input, fn) {
    var box = input && input.parentElement;
    for (var d = 0; d < 3 && box && box !== document.body && box !== document.documentElement; d++, box = box.parentElement) {
      if (containerHasPaymentRisk(box, input)) break;
      var hit = fn(box);
      if (hit) return hit;
    }
    return null;
  }

  function findContainerButton(input, sel, re) {
    return walkPromoContainers(input, function (box) {
      var btns = box.querySelectorAll(sel);
      for (var i = 0; i < btns.length; i++) {
        var btn = btns[i];
        if (btn === input || !isVisible(btn) || btn.disabled || btn.getAttribute('aria-disabled') === 'true') continue;
        if (!isSafeAnchor(btn) || isDangerousButton(btn)) continue;
        if (((btn.type || '').toLowerCase() === 'submit') && btn.form && formHasPaymentRisk(btn.form, input)) continue;
        if (re.test(buttonLabel(btn))) return btn;
      }
      return null;
    });
  }

  function findApplyButton(input) {
    return findContainerButton(input, 'button, input[type="button"], input[type="submit"], [role="button"]', APPLY_BTN_RE);
  }

  function findRemoveButton(input) {
    var p1 = input && input.parentElement, p2 = p1 && p1.parentElement;
    var box = p1;
    for (var d = 0; d < 2 && box && box !== document.body && box !== document.documentElement; d++, box = box.parentElement) {
      if (containerHasPaymentRisk(box, input)) break;
      if (matchesEither(CART_ITEM_RE, (box.className || '') + ' ' + (box.id || ''))) break;
      if (box.querySelector('[class*="cart-item" i], [class*="line-item" i], [class*="product-row" i], [class*="order-item" i]')) break;
      PRICE_RE.lastIndex = 0;
      var prices = visibleText(box, 600).match(PRICE_RE);
      if (prices && prices.length > 1) break;
      var btns = box.querySelectorAll('button, a, input[type="button"], [role="button"]');
      for (var i = 0; i < btns.length; i++) {
        var btn = btns[i];
        if (btn === input || !isVisible(btn) || btn.disabled || btn.getAttribute('aria-disabled') === 'true') continue;
        if (!isSafeAnchor(btn) || isDangerousButton(btn)) continue;
        if (((btn.type || '').toLowerCase() === 'submit') && btn.form && formHasPaymentRisk(btn.form, input)) continue;
        var lbl = buttonLabel(btn);
        if (!REMOVE_BTN_RE.test(lbl)) continue;
        var sameWrap = btn.parentElement === p1 || (p2 && btn.parentElement === p2);
        var chip = btn.parentElement;
        var chipMeta = [lbl, btn.getAttribute('aria-label'), btn.name, btn.id, btn.className, chip ? (chip.className + ' ' + chip.id + ' ' + visibleText(chip, 80)) : ''].join(' ');
        if (sameWrap || matchesEither(PROMO_CHIP_RE, chipMeta)) return btn;
      }
    }
    return null;
  }

  function parseCurrency(sym) {
    var s = (sym || '').toUpperCase().replace(/\s+/g, '');
    if (s === 'US$' || s === 'USD' || s === '$') return 'USD';
    if (s === 'CA$' || s === 'CAD') return 'CAD';
    if (s === 'A$' || s === 'AU$' || s === 'AUD') return 'AUD';
    if (s === '\u20ac' || s === 'EUR') return 'EUR';
    if (s === '\u00a3' || s === 'GBP') return 'GBP';
    if (s === '\u00a5' || s === 'JPY') return 'JPY';
    if (s === '\u20b9' || s === 'INR') return 'INR';
    return s === 'CHF' ? 'CHF' : 'USD';
  }

  function parseNumberCents(rawNum) {
    var s = rawNum.replace(/[\s\u00a0\u202f]/g, '');
    if (/,\d{1,2}$/.test(s)) s = s.replace(/\./g, '').replace(',', '.');
    else if (/\.\d{1,2}$/.test(s)) s = s.replace(/,/g, '');
    else s = s.replace(/[.,]/g, '');
    var n = parseFloat(s);
    return (!isFinite(n) || n < 0 || n > 10000000) ? -1 : Math.round(n * 100);
  }

  function isNegMatch(pre, suf) {
    if (!pre) return false;
    return pre.charAt(0) === '(' ? !!suf : true;
  }

  function extractPrices(text) {
    var res = [], m;
    PRICE_RE.lastIndex = 0;
    while ((m = PRICE_RE.exec(text)) !== null) {
      var neg = isNegMatch(m[1], m[4]) || isNegMatch(m[5], m[8]);
      var cur = parseCurrency(m[2] || m[7]);
      var cents = parseNumberCents(m[3] || m[6]);
      if (cents >= 0) res.push({ cents: cents, currency: cur, neg: neg });
    }
    return res;
  }

  function readPrices() {
    var nodes = document.querySelectorAll('tr, li, div, p, span, dd, dt, td, strong, b');
    var bestTotal = null, bestSub = null, bestDisc = null;
    for (var i = 0; i < nodes.length; i++) {
      var el = nodes[i];
      if (el.hidden) continue;
      var raw = el.textContent || '';
      if (!raw || raw.length > 350) continue;
      if (el.tagName !== 'DT' && !/\d/.test(raw)) continue;
      if (!isVisible(el)) continue;
      var txt = visibleText(el, 150);
      if (!txt || txt.length > 140) continue;
      if (el.tagName === 'DT' && el.nextElementSibling && el.nextElementSibling.tagName === 'DD' && isVisible(el.nextElementSibling)) {
        txt = normText(txt + ' ' + visibleText(el.nextElementSibling, 80));
      }
      var prices = extractPrices(txt);
      if (prices.length === 0 || prices.length > 2) continue;
      var p = prices[prices.length - 1], len = txt.length;
      var isSub = SUBTOTAL_RE.test(txt);
      var isDisc = DISCOUNT_RE.test(txt);
      if (isSub) {
        if (!bestSub || len < bestSub.len) bestSub = { cents: p.cents, currency: p.currency, len: len };
      } else if (TOTAL_RE.test(txt) && !isDisc && !p.neg) {
        var prio = TOTAL_STRONG_RE.test(txt) ? 2 : 1;
        if (!bestTotal || prio > bestTotal.prio || (prio === bestTotal.prio && len <= bestTotal.len)) {
          bestTotal = { cents: p.cents, currency: p.currency, len: len, prio: prio };
        }
      }
      if (isDisc && !BANNER_NOISE_RE.test(txt) && (p.neg || len <= 64)) {
        var dPrio = p.neg ? 2 : 1;
        if (!bestDisc || dPrio > bestDisc.prio || (dPrio === bestDisc.prio && len <= bestDisc.len)) {
          bestDisc = { cents: p.cents, currency: p.currency, len: len, prio: dPrio };
        }
      }
    }
    var cur = (bestTotal && bestTotal.currency) || (bestSub && bestSub.currency) || (bestDisc && bestDisc.currency) || 'USD';
    return {
      total_cents: bestTotal ? bestTotal.cents : -1,
      subtotal_cents: bestSub ? bestSub.cents : -1,
      discount_cents: bestDisc ? bestDisc.cents : 0,
      currency: cur
    };
  }

  function extractPageCodes() {
    var sel = 'header, [role="banner"], [class*="banner"], [class*="promo"], [class*="announce"], [class*="coupon"], [class*="discount"], [class*="offer"], [class*="cart"], [class*="checkout"]';
    var roots = document.querySelectorAll(sel), seen = {}, out = [], scanned = 0;
    function scanText(txt) {
      if (!txt || txt.length > 400) return;
      PAGE_CODE_RE.lastIndex = 0;
      var m;
      while ((m = PAGE_CODE_RE.exec(txt)) !== null && out.length < 8) {
        var before = txt.slice(Math.max(0, m.index - 24), m.index);
        if (BAD_CODE_PREFIX_RE.test(before)) continue;
        var code = (m[1] || '').toUpperCase();
        if (!code || STOP_WORDS[code] || seen[code] || !/[A-Z0-9]/.test(code)) continue;
        seen[code] = 1;
        var lm = txt.match(SAFE_LABEL_RE);
        out.push({ code: code, label: lm ? lm[0] : '' });
      }
    }
    for (var i = 0; i < roots.length && out.length < 8 && scanned < 200; i++) {
      var el = roots[i];
      if (!isVisible(el)) continue;
      scanned++;
      var txt = visibleText(el, 410);
      if (txt.length <= 400) {
        scanText(txt);
      } else {
        var kids = el.querySelectorAll('p, span, div, strong, b, em, a, li, small, h1, h2, h3, h4');
        for (var k = 0; k < kids.length && out.length < 8 && scanned < 200; k++) {
          if (!isVisible(kids[k])) continue;
          scanned++;
          var kt = visibleText(kids[k], 410);
          if (kt.length <= 400) scanText(kt);
        }
      }
    }
    return out;
  }

  function setNativeValue(input, val) {
    var desc = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value');
    if (desc && desc.set) desc.set.call(input, val);
    else input.value = val;
    if (input._valueTracker && typeof input._valueTracker.setValue === 'function') {
      input._valueTracker.setValue(val === '' ? ' ' : '');
    }
    input.dispatchEvent(new Event('input', { bubbles: true }));
    input.dispatchEvent(new Event('change', { bubbles: true }));
  }

  var busyTimer = null;
  function withBusy(fn) {
    clearTimeout(busyTimer);
    busyTimer = null;
    window.__keaShoppingBusy = true;
    try { return fn(); }
    finally {
      busyTimer = setTimeout(function () { busyTimer = null; window.__keaShoppingBusy = false; }, 50);
    }
  }

  function readStatusText(input) {
    var strictSel = '[role="alert"], .error, .invalid, .success, .applied, .message, .status';
    var promoSel = strictSel + ', [class*="promo"], [class*="coupon"], [class*="discount"]';
    var bestMatch = '', bestAlert = '';
    function inspect(root, sel) {
      if (!root) return;
      var els = root.querySelectorAll(sel);
      for (var i = 0; i < els.length; i++) {
        var el = els[i];
        if (!isVisible(el) || el.tagName === 'BUTTON' || el.tagName === 'INPUT') continue;
        var t = visibleText(el, 170);
        if (!t || t.length > 160 || BANNER_NOISE_RE.test(t)) continue;
        if (REJECT_RE.test(t) || APPLY_STATUS_RE.test(t)) {
          if (!bestMatch || t.length < bestMatch.length) bestMatch = t;
        } else if (el.getAttribute('role') === 'alert' && (!bestAlert || t.length < bestAlert.length)) {
          bestAlert = t;
        }
      }
    }
    if (input) walkPromoContainers(input, function (box) { inspect(box, promoSel); return bestMatch ? true : null; });
    if (!bestMatch) inspect(document, strictSel);
    return bestMatch || bestAlert;
  }

  var disabled = false, lastSig = null, wasDetected = false, scanTimer = null;
  var bootTimers = [], observer = null, origPushState = null, origReplaceState = null;

  function post(msg) {
    try {
      var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.keaShopping;
      if (h) h.postMessage(msg);
    } catch (_) {}
  }

  function scan() {
    if (disabled) return;
    var input = findPromoInput(), toggle = findRevealToggle(), prices = readPrices();
    var urlCue = URL_CUE_RE.test((location.pathname || '') + ' ' + (document.title || ''));
    if ((input || toggle) && (prices.total_cents >= 0 || prices.subtotal_cents >= 0 || urlCue)) {
      var msg = {
        kind: 'detected', url: location.href, host: location.hostname,
        total_cents: prices.total_cents, subtotal_cents: prices.subtotal_cents,
        discount_cents: prices.discount_cents, currency: prices.currency,
        has_input: !!input, has_toggle: !!toggle, page_codes: extractPageCodes()
      };
      var sig = JSON.stringify(msg);
      if (sig !== lastSig) { lastSig = sig; wasDetected = true; post(msg); }
    } else if (wasDetected) {
      wasDetected = false; lastSig = null;
      post({ kind: 'gone', url: location.href });
    }
  }

  function scheduleScan() {
    if (disabled) return;
    clearTimeout(scanTimer);
    scanTimer = setTimeout(function () { scanTimer = null; scan(); }, 350);
  }

  function onPopState() { scheduleScan(); }
  function onLoad() { scan(); }

  function start() {
    if (document.readyState === 'complete') scan();
    else window.addEventListener('load', onLoad);
    bootTimers.push(setTimeout(scan, 600), setTimeout(scan, 2000));
    window.addEventListener('popstate', onPopState);
    try {
      if (window.history && typeof history.pushState === 'function' && !origPushState) {
        var ps = origPushState = history.pushState;
        history.pushState = function () { var r = ps.apply(this, arguments); scheduleScan(); return r; };
      }
      if (window.history && typeof history.replaceState === 'function' && !origReplaceState) {
        var rs = origReplaceState = history.replaceState;
        history.replaceState = function () { var r = rs.apply(this, arguments); scheduleScan(); return r; };
      }
    } catch (_) {}
    if (typeof MutationObserver === 'function' && !observer) {
      observer = new MutationObserver(scheduleScan);
      if (document.documentElement || document) observer.observe(document.documentElement || document, { childList: true, subtree: true });
    }
  }
  start();

  window.__keaShopping = {
    snapshot: function () {
      var input = findPromoInput(), toggle = findRevealToggle(), prices = readPrices();
      return {
        url: location.href, host: location.hostname,
        total_cents: prices.total_cents, subtotal_cents: prices.subtotal_cents,
        discount_cents: prices.discount_cents, currency: prices.currency,
        has_input: !!input, has_toggle: !!toggle
      };
    },
    tryCode: function (code, expectedUrl) {
      if (expectedUrl && location.href !== expectedUrl) {
        return { ok: false, url_changed: true, removed: false, message: 'url_changed' };
      }
      return withBusy(function () {
        var removed = false;
        var input = findPromoInput();
        if (!input) {
          var toggle = findRevealToggle();
          if (toggle) {
            toggle.click();
            if (expectedUrl && location.href !== expectedUrl) return { ok: false, url_changed: true, removed: false, message: 'url_changed' };
            input = findPromoInput();
          }
        }
        if (!input) return { ok: false, url_changed: false, removed: false, reason: 'no_input', message: 'no_input' };
        var rem = findRemoveButton(input);
        if (rem) {
          rem.click();
          removed = true;
          if (expectedUrl && location.href !== expectedUrl) return { ok: false, url_changed: true, removed: true, message: 'url_changed' };
          input = findPromoInput();
          if (!input) {
            var reopen = findRevealToggle();
            if (reopen) {
              reopen.click();
              if (expectedUrl && location.href !== expectedUrl) return { ok: false, url_changed: true, removed: true, message: 'url_changed' };
              input = findPromoInput();
            }
          }
        }
        if (!input || isSensitiveInput(input)) return { ok: false, url_changed: false, removed: removed, reason: 'no_input', message: 'no_input' };
        try { input.focus({ preventScroll: true }); } catch (_) {}
        setNativeValue(input, String(code || ''));
        if (expectedUrl && location.href !== expectedUrl) {
          return { ok: false, url_changed: true, removed: removed, message: 'url_changed' };
        }
        var btn = findApplyButton(input);
        if (!btn || isDangerousButton(btn)) return { ok: false, url_changed: false, removed: removed, reason: 'no_apply', message: 'no_apply' };
        btn.click();
        if (expectedUrl && location.href !== expectedUrl) {
          return { ok: false, clicked: true, removed: removed, url_changed: true, message: 'url_changed' };
        }
        return { ok: true, clicked: true, removed: removed, url_changed: false, message: '' };
      });
    },
    pollResult: function (expectedUrl, preTotal, preDiscount, baselineTotal, baselineDiscount) {
      if (expectedUrl && location.href !== expectedUrl) {
        return { url_changed: true, status_text: '', message: 'url_changed' };
      }
      var prices = readPrices(), input = findPromoInput(), statusText = readStatusText(input);
      var totalImproved = typeof preTotal === 'number' && preTotal >= 0 && prices.total_cents >= 0 && prices.total_cents < preTotal;
      var discountImproved = typeof preDiscount === 'number' && preDiscount >= 0 && prices.discount_cents > preDiscount;
      var rejected = !totalImproved && !discountImproved && REJECT_RE.test(statusText);
      var applied = totalImproved || discountImproved || (!rejected && APPLY_STATUS_RE.test(statusText));
      return {
        url_changed: false, total_cents: prices.total_cents, subtotal_cents: prices.subtotal_cents,
        discount_cents: prices.discount_cents, currency: prices.currency,
        total_improved: totalImproved, discount_improved: discountImproved,
        status_text: statusText, message: statusText, rejected: rejected, applied: applied
      };
    },
    clearCode: function (expectedUrl) {
      if (expectedUrl && location.href !== expectedUrl) return false;
      return withBusy(function () {
        var input = findPromoInput();
        var rem = input ? findRemoveButton(input) : null;
        if (rem) { rem.click(); return true; }
        if (input) { setNativeValue(input, ''); return true; }
        return true;
      });
    },
    enable: function () {
      if (!disabled) return;
      disabled = false;
      lastSig = null;
      start();
    },
    disable: function () {
      disabled = true;
      clearTimeout(scanTimer); scanTimer = null;
      clearTimeout(busyTimer); busyTimer = null; window.__keaShoppingBusy = false;
      for (var i = 0; i < bootTimers.length; i++) clearTimeout(bootTimers[i]);
      bootTimers = [];
      if (observer) { observer.disconnect(); observer = null; }
      window.removeEventListener('load', onLoad);
      window.removeEventListener('popstate', onPopState);
      try {
        if (origPushState) { history.pushState = origPushState; origPushState = null; }
        if (origReplaceState) { history.replaceState = origReplaceState; origReplaceState = null; }
      } catch (_) {}
    }
  };
})();
