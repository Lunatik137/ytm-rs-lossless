/**
 * Spotube Lyrics & Podcast Alignment Worker (Cloudflare Workers + KV)
 *
 * Secrets (set via `npx wrangler secret put <NAME>`, NEVER commit to git):
 *   - GEMINI_API_KEY   : Google Gemini API key (music ASR lyrics polishing)
 *   - GROQ_API_KEY     : Groq API key (Whisper Large v3 Turbo podcast alignment)
 *   - APP_CLIENT_TOKEN : Optional shared client token checked via X-Spotube-Token
 *
 * KV binding:
 *   - LYRICS_KV        : Persistent shared cache for polished lyrics & podcast offsets
 */

const GEMINI_MODELS = ["gemini-2.5-flash", "gemini-2.5-flash-lite", "gemini-3.5-flash-lite"];
const GROQ_PODCAST_MODEL = "whisper-large-v3-turbo";
const GROQ_MUSIC_MODEL = "whisper-large-v3";

/**
 * SQLite-backed Durable Object pinned via `locationHint: "wnam"` (Western North America)
 * so outbound Google Gemini API requests always egress from a US Cloudflare node
 * instead of HKG/restricted Asian PoPs.
 */
export class GeminiProxyDO {
  constructor(state, env) {
    this.env = env;
  }

  async fetch(request) {
    if (!this.env.GEMINI_API_KEY) {
      return jsonResponse({ error: "GEMINI_API_KEY is not configured" }, 500);
    }
    const body = await request.text();
    let lastResp = null;
    for (const model of GEMINI_MODELS) {
      const url = `https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent?key=${encodeURIComponent(
        this.env.GEMINI_API_KEY
      )}`;
      const resp = await fetch(url, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body,
      });
      if (resp.ok) {
        return new Response(await resp.text(), {
          status: resp.status,
          headers: {
            "Content-Type": "application/json; charset=utf-8",
            "X-Gemini-Model": model,
          },
        });
      }
      lastResp = resp;
    }
    return new Response(lastResp ? await lastResp.text() : '{"error":"Gemini failed"}', {
      status: lastResp ? lastResp.status : 502,
      headers: { "Content-Type": "application/json; charset=utf-8" },
    });
  }
}

function jsonResponse(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}

function sanitizeKey(raw) {
  return String(raw || "")
    .trim()
    .replace(/[^a-zA-Z0-9._:-]/g, "_")
    .slice(0, 128);
}

function isAuthorized(request, env) {
  const expected = env.APP_CLIENT_TOKEN;
  if (!expected) return true;
  const provided = request.headers.get("X-Spotube-Token") || "";
  return provided.length > 0 && provided === expected;
}

function remapWordsToTiming(newText, origLine) {
  const tokens = String(newText || "")
    .trim()
    .split(/\s+/)
    .filter(Boolean);
  const startMs = Number(origLine.startMs) || 0;
  const endMs = Math.max(startMs + 300, Number(origLine.endMs) || startMs + 1000);
  if (tokens.length === 0) {
    return origLine.words || [];
  }

  const origWords = Array.isArray(origLine.words) ? origLine.words : [];
  // Exact word count match: keep original per-word timestamps verbatim!
  if (origWords.length === tokens.length) {
    return tokens.map((tok, i) => ({
      startMs: Number(origWords[i].startMs) || startMs,
      durMs: Math.max(1, Number(origWords[i].durMs) || 120),
      text: tok,
    }));
  }

  // Word count changed slightly (e.g. "sơ cam" -> "scam"): distribute by character weight cleanly within [startMs, endMs].
  const totalWeight = tokens.reduce((sum, t) => sum + Math.max(1, t.length), 0);
  const span = Math.max(1, endMs - startMs);
  let cursor = startMs;
  return tokens.map((tok, i) => {
    const isLast = i === tokens.length - 1;
    const share = Math.max(1, Math.round((span * Math.max(1, tok.length)) / totalWeight));
    const nextCursor = isLast ? endMs : Math.min(endMs - 1, cursor + share);
    const word = {
      startMs: cursor,
      durMs: Math.max(1, nextCursor - cursor),
      text: tok,
    };
    cursor = Math.min(endMs - 1, nextCursor);
    return word;
  });
}

function cleanPolishedLine(text) {
  let s = String(text || "").normalize("NFC").replace(/\uFFFD/g, "").replace(/\s+/g, " ").trim();
  if (s.length > 1 && !s.endsWith("...") && /[.,;:]$/.test(s)) {
    s = s.slice(0, -1).trim();
  }
  return s;
}

const SECTION_HEADER_RE =
  /^\s*(?:\[[^\]]{1,48}\]|\((?:intro|outro|verse|chorus|pre-chorus|post-chorus|bridge|hook|rap|interlude|instrumental|điệp khúc|lời\s*\d*|đoạn\s*\d*)[^)]*\)|(?:verse|chorus|pre-chorus|bridge|intro|outro|hook|điệp khúc)\s*\d*\s*:?)\s*$/i;

function parseReferenceLines(raw) {
  if (!raw) return [];
  let items = [];
  if (Array.isArray(raw)) {
    items = raw;
  } else if (typeof raw === "string") {
    const trimmed = raw.trim();
    if (!trimmed) return [];
    if (trimmed.startsWith("[")) {
      try {
        const parsed = JSON.parse(trimmed);
        if (Array.isArray(parsed)) items = parsed;
      } catch (_) {
        items = trimmed.split(/\r?\n/);
      }
    } else {
      items = trimmed.split(/\r?\n/);
    }
  }
  const out = [];
  for (const item of items) {
    const line = String(item || "").replace(/\s+/g, " ").trim();
    if (!line || line.length > 260) continue;
    if (SECTION_HEADER_RE.test(line)) continue;
    out.push(line);
    if (out.length >= 220) break;
  }
  return out;
}

function flattenWhisperWords(transcribed) {
  const flat = [];
  const cues = Array.isArray(transcribed?.cues) ? transcribed.cues : [];
  for (const cue of cues) {
    const timed = Array.isArray(cue.timedWords) ? cue.timedWords : [];
    if (timed.length > 0) {
      for (const w of timed) {
        const text = String(w.text || "").trim();
        if (!text) continue;
        const startMs = Math.max(0, Math.round(Number(w.startMs) || 0));
        const durMs = Math.max(1, Math.round(Number(w.durMs) || 120));
        flat.push({ startMs, endMs: startMs + durMs, text });
      }
    } else {
      const tokens = String(cue.text || "").trim().split(/\s+/).filter(Boolean);
      if (tokens.length === 0) continue;
      const startMs = Math.max(0, Math.round((Number(cue.start) || 0) * 1000));
      const endMs = Math.max(startMs + 200, Math.round((Number(cue.end) || 0) * 1000));
      const span = Math.max(1, endMs - startMs);
      const step = span / tokens.length;
      for (let i = 0; i < tokens.length; i++) {
        const ws = Math.round(startMs + i * step);
        const we = i === tokens.length - 1 ? endMs : Math.max(ws + 1, Math.round(startMs + (i + 1) * step));
        flat.push({ startMs: ws, endMs: we, text: tokens[i] });
      }
    }
  }
  return flat;
}

function parseIndexPairsResponse(rawText, expectedLen, maxWordIdx) {
  let parsed = null;
  try {
    parsed = JSON.parse(rawText);
  } catch (_) {
    const jsonStart = rawText.indexOf("[");
    const jsonEnd = rawText.lastIndexOf("]");
    if (jsonStart < 0 || jsonEnd <= jsonStart) return null;
    parsed = JSON.parse(rawText.slice(jsonStart, jsonEnd + 1));
  }
  // Unwrap object wrapper if LLM returned { alignments: [...] } or { lines: [...] }
  if (parsed && !Array.isArray(parsed) && typeof parsed === "object") {
    const firstArr = Object.values(parsed).find((v) => Array.isArray(v));
    if (firstArr) parsed = firstArr;
  }
  if (!Array.isArray(parsed) || parsed.length === 0) return null;

  const pairs = new Array(expectedLen).fill(null);
  let matched = 0;

  const isTripletFormat = parsed.some(
    (entry) =>
      (Array.isArray(entry) && entry.length >= 3) ||
      (entry && typeof entry === "object" && !Array.isArray(entry))
  );
  if (isTripletFormat) {
    for (const entry of parsed) {
      let li, s, e;
      if (Array.isArray(entry) && entry.length >= 3) {
        [li, s, e] = [Number(entry[0]), Number(entry[1]), Number(entry[2])];
      } else if (entry && typeof entry === "object") {
        li = Number(entry.i ?? entry.lineIdx ?? entry.line ?? entry.lineIndex ?? entry.index);
        s = Number(entry.s ?? entry.startWordIdx ?? entry.startIdx ?? entry.start);
        e = Number(entry.e ?? entry.endWordIdx ?? entry.endIdx ?? entry.end);
      } else {
        continue;
      }
      if (
        Number.isInteger(li) && li >= 0 && li < expectedLen &&
        Number.isInteger(s) && Number.isInteger(e) && s >= 0 && e >= s
      ) {
        const clampedS = Math.min(s, maxWordIdx);
        const clampedE = Math.min(Math.max(clampedS, e), maxWordIdx);
        if (pairs[li] === null) matched++;
        pairs[li] = [clampedS, clampedE];
      }
    }
  } else if (parsed.length === expectedLen) {
    for (let li = 0; li < expectedLen; li++) {
      const entry = parsed[li];
      if (Array.isArray(entry) && entry.length >= 2) {
        const s = Number(entry[0]);
        const e = Number(entry[1]);
        if (Number.isInteger(s) && Number.isInteger(e) && s >= 0 && e >= s) {
          const clampedS = Math.min(s, maxWordIdx);
          const clampedE = Math.min(Math.max(clampedS, e), maxWordIdx);
          pairs[li] = [clampedS, clampedE];
          matched++;
        }
      }
    }
  }

  const minRequired = Math.max(2, Math.min(4, Math.floor(expectedLen * 0.1)));
  return matched >= minRequired ? pairs : null;
}

async function callLlmAlignIndices(env, title, artist, refLines, whisperWords) {
  const maxWords = Math.min(whisperWords.length, 1800);
  const compactWords = [];
  for (let i = 0; i < maxWords; i++) {
    compactWords.push(`${i}:${whisperWords[i].text}`);
  }
  const numberedRefs = refLines.map((line, i) => `${i}: ${line}`);

  const systemInstruction = [
    "Bạn là công cụ căn mốc thời gian lời bài hát (forced alignment).",
    "Đầu vào gồm:",
    "- W: danh sách các từ Whisper nghe được theo thứ tự thời gian, định dạng `index:word` (có thể sai chính tả/sai dấu/thiếu từ).",
    "- R: danh sách N dòng lời gốc chuẩn của bài hát (đánh số 0..N-1).",
    "Nhiệm vụ: Tìm các dòng trong R thực sự xuất hiện trong W (khớp âm tiết/ngữ nghĩa dù Whisper nghe sai dấu hoặc sai phụ âm), rồi trả về mảng JSON các bộ ba `[lineIdx, startWordIdx, endWordIdx]`.",
    "Quy tắc BẮT BUỘC:",
    "1. CHỈ trả về mảng JSON các bộ ba số nguyên `[[lineIdx, startWordIdx, endWordIdx], ...]` với `0 <= lineIdx < N` và `0 <= startWordIdx <= endWordIdx < W.length`.",
    "2. Bỏ qua các dòng không xuất hiện trong W (không cần điền null).",
    "3. Thứ tự `startWordIdx` phải tăng dần theo thời gian (điệp khúc lặp lại trỏ tới lần xuất hiện tiếp theo trong W).",
    "4. Tuyệt đối KHÔNG trả về chữ, KHÔNG markdown, KHÔNG giải thích — chỉ mảng JSON thuần.",
  ].join("\n");

  const userPayload = [
    `Bài hát: "${title || ""}" — Nghệ sĩ: "${artist || ""}"`,
    `Số dòng R (N): ${refLines.length}`,
    `Số từ W: ${maxWords}`,
    "W:",
    compactWords.join(" "),
    "R:",
    numberedRefs.join("\n"),
  ].join("\n");

  if (env.GEMINI_API_KEY) {
    const reqBody = JSON.stringify({
      systemInstruction: { parts: [{ text: systemInstruction }] },
      contents: [{ role: "user", parts: [{ text: userPayload }] }],
      safetySettings: [
        { category: "HARM_CATEGORY_HARASSMENT", threshold: "BLOCK_NONE" },
        { category: "HARM_CATEGORY_HATE_SPEECH", threshold: "BLOCK_NONE" },
        { category: "HARM_CATEGORY_SEXUALLY_EXPLICIT", threshold: "BLOCK_NONE" },
        { category: "HARM_CATEGORY_DANGEROUS_CONTENT", threshold: "BLOCK_NONE" },
      ],
      generationConfig: {
        temperature: 0.05,
        responseMimeType: "application/json",
      },
    });
    try {
      let resp;
      if (env.GEMINI_PROXY) {
        const id = env.GEMINI_PROXY.idFromName("us-wnam-v1");
        const stub = env.GEMINI_PROXY.get(id, { locationHint: "wnam" });
        resp = await stub.fetch("https://gemini-proxy/generate", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: reqBody,
        });
      } else {
        const url = `https://generativelanguage.googleapis.com/v1beta/models/${GEMINI_MODELS[0]}:generateContent?key=${encodeURIComponent(
          env.GEMINI_API_KEY
        )}`;
        resp = await fetch(url, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: reqBody,
        });
      }
      if (resp.ok) {
        const data = await resp.json();
        const parts = data?.candidates?.[0]?.content?.parts || [];
        const rawText = parts.map((p) => p.text || "").join("").trim();
        const pairs = parseIndexPairsResponse(rawText, refLines.length, maxWords - 1);
        if (pairs) return { provider: "gemini", pairs };
      }
    } catch (_) {
      // Fall through to Groq LLM
    }
  }

  if (env.GROQ_API_KEY) {
    const models = ["openai/gpt-oss-120b", "qwen/qwen3.8-27b"];
    for (const model of models) {
      try {
        const resp = await fetch("https://api.groq.com/openai/v1/chat/completions", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${env.GROQ_API_KEY}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            model,
            temperature: 0.05,
            messages: [
              {
                role: "system",
                content: "Return ONLY a valid JSON array of integer triplets [[lineIdx, startWordIdx, endWordIdx], ...]. No markdown, no explanation.",
              },
              { role: "user", content: `${systemInstruction}\n\n${userPayload}` },
            ],
          }),
        });
        if (!resp.ok) continue;
        const data = await resp.json();
        const rawText = String(data?.choices?.[0]?.message?.content || "").trim();
        const pairs = parseIndexPairsResponse(rawText, refLines.length, maxWords - 1);
        if (pairs) return { provider: "groq-llm", pairs };
      } catch (_) {
        continue;
      }
    }
  }

  return null;
}

function buildAlignedLinesFromIndices(refLines, whisperWords, pairs, totalDurMs) {
  const n = refLines.length;
  const lastWhisperEnd =
    whisperWords.length > 0 ? whisperWords[whisperWords.length - 1].endMs : 0;
  const hardDurMs = Number(totalDurMs) > 0 ? Number(totalDurMs) : 0;
  const songEndMs = hardDurMs > 0
    ? Math.max(hardDurMs, lastWhisperEnd + 300)
    : Math.max(lastWhisperEnd + 500, n * 2500);

  // Collect all candidate anchors and select the Longest Increasing Subsequence (LIS) by startMs.
  // This guarantees a single bad LLM jump (e.g. matching 1st chorus to 2nd chorus at 138s)
  // is automatically discarded instead of wiping out all 30+ valid anchors after it.
  const candidates = [];
  for (let i = 0; i < n; i++) {
    const pair = pairs[i];
    if (!pair) continue;
    const [s, e] = pair;
    const ws = whisperWords[s];
    const we = whisperWords[e];
    if (!ws || !we) continue;
    if (hardDurMs > 0 && ws.startMs > hardDurMs + 1500) continue;
    candidates.push({ i, s, e, startMs: ws.startMs, endMs: Math.max(ws.startMs + 300, we.endMs) });
  }

  const anchors = new Array(n).fill(null);
  if (candidates.length > 0) {
    const m = candidates.length;
    const dp = new Array(m).fill(1);
    const parent = new Array(m).fill(-1);
    let bestEnd = 0;
    for (let j = 0; j < m; j++) {
      for (let k = 0; k < j; k++) {
        // Require at least 650ms per skipped line so an accidental late match on line 0
        // (e.g. 36.9s when line 4 is 37.3s) cannot squish 4 lines into 0.4s.
        const minGapMs = (candidates[j].i - candidates[k].i) * 650;
        if (candidates[k].startMs + minGapMs <= candidates[j].startMs && dp[k] + 1 > dp[j]) {
          dp[j] = dp[k] + 1;
          parent[j] = k;
        }
      }
      if (dp[j] > dp[bestEnd]) bestEnd = j;
    }
    const chain = [];
    for (let cur = bestEnd; cur !== -1; cur = parent[cur]) {
      chain.push(candidates[cur]);
    }
    chain.reverse();
    let lastValidStartMs = -1;
    for (const c of chain) {
      let rawStart = c.startMs;
      // If Whisper included stray beat/earlier-line words before a >= 2.8s internal silence gap,
      // pull the line start forward to the real vocal cluster after the last big internal gap.
      if (c.e > c.s) {
        let splitIdx = -1;
        for (let wIdx = c.s; wIdx < c.e; wIdx++) {
          if (whisperWords[wIdx] && whisperWords[wIdx + 1]) {
            const gap = whisperWords[wIdx + 1].startMs - whisperWords[wIdx].startMs;
            if (gap >= 2800 && c.endMs - whisperWords[wIdx + 1].startMs <= 7500) {
              splitIdx = wIdx + 1;
            }
          }
        }
        if (splitIdx > c.s && whisperWords[splitIdx]) {
          rawStart = Math.max(rawStart, whisperWords[splitIdx].startMs - 300);
        }
      }
      const startMs = Math.max(lastValidStartMs >= 0 ? lastValidStartMs : 0, rawStart);
      const maxLineSpan = Math.max(5500, refLines[c.i].length * 115);
      const endMs = Math.max(startMs + 300, Math.min(c.endMs, startMs + maxLineSpan));
      anchors[c.i] = { startMs, endMs, s: c.s, e: c.e };
      lastValidStartMs = startMs;
    }
    // Guard against Whisper matching a stray intro beat sound at 0-3s to a short ad-lib line 0
    // (e.g. "Na na na na" at 0.8s followed by a 10s+ instrumental intro before line 1 at 16.9s).
    if (
      n >= 2 &&
      anchors[0] &&
      anchors[1] &&
      anchors[0].startMs < 3500 &&
      refLines[0].length <= 18 &&
      anchors[1].startMs - anchors[0].endMs >= 8000
    ) {
      anchors[0] = null;
    }
  }

  // Measure this song's own real singing pace (median ms/char across anchored lines)
  // so unanchored lead-in lines match a fast rap/remix OR a slow ballad accurately.
  const paceSamples = [];
  for (let i = 0; i < n; i++) {
    const a = anchors[i];
    if (!a) continue;
    const chars = Math.max(8, refLines[i].length);
    const span = a.endMs - a.startMs;
    if (span >= 500 && span <= 8000) {
      paceSamples.push(span / chars);
    }
  }
  paceSamples.sort((a, b) => a - b);
  const medianMsPerChar = paceSamples.length >= 3
    ? Math.min(95, Math.max(32, paceSamples[Math.floor(paceSamples.length / 2)]))
    : 58;

  // Interpolate missing lines smoothly between surrounding anchors by character weight.
  let idx = 0;
  while (idx < n) {
    if (anchors[idx]) {
      idx++;
      continue;
    }
    const gapStart = idx;
    while (idx < n && !anchors[idx]) idx++;
    const gapEnd = idx; // exclusive
    const missingCount = gapEnd - gapStart;

    const prevAnchor = gapStart > 0 ? anchors[gapStart - 1] : null;
    const nextAnchor = gapEnd < n ? anchors[gapEnd] : null;

    const estMissingMs = refLines
      .slice(gapStart, gapEnd)
      .reduce((sum, line) => sum + Math.min(4200, Math.max(1100, Math.round(line.length * medianMsPerChar))), 0);

    let windowStart = prevAnchor
      ? prevAnchor.endMs
      : Math.max(0, nextAnchor ? Math.max(0, nextAnchor.startMs - estMissingMs) : 0);
    const windowEnd = nextAnchor
      ? Math.max(windowStart, nextAnchor.startMs)
      : Math.min(songEndMs, Math.max(windowStart + missingCount * 1500, songEndMs));

    // If there is a long instrumental break / DJ drop between prevAnchor and nextAnchor,
    // right-align the missing lead-in lines just before nextAnchor so the instrumental break
    // stays empty (allowing the client to display `• • •` dots cleanly).
    if (prevAnchor && nextAnchor && windowEnd - windowStart > estMissingMs + 5500) {
      windowStart = Math.max(prevAnchor.endMs + 5200, windowEnd - estMissingMs);
    }

    // If an unanchored gap is squeezed (< 900ms/line) because nextAnchor absorbed its words,
    // borrow surplus time from nextAnchor so no line flashes by in 0.2s.
    const minNeededMs = missingCount * 950;
    if (nextAnchor && windowEnd - windowStart < minNeededMs) {
      const nextNatural = Math.max(1000, Math.round(refLines[gapEnd].length * medianMsPerChar * 0.7));
      const nextSurplus = Math.max(0, (nextAnchor.endMs - nextAnchor.startMs) - nextNatural);
      if (nextSurplus > 200) {
        const borrow = Math.min(nextSurplus, minNeededMs - (windowEnd - windowStart));
        nextAnchor.startMs += borrow;
      }
    }

    const effectiveWindowEnd = nextAnchor
      ? Math.max(windowStart, nextAnchor.startMs)
      : windowEnd;

    const weights = [];
    let totalWeight = 0;
    for (let k = gapStart; k < gapEnd; k++) {
      const w = Math.max(4, refLines[k].length);
      weights.push(w);
      totalWeight += w;
    }
    const span = Math.max(0, effectiveWindowEnd - windowStart);
    let cursor = windowStart;
    for (let k = gapStart; k < gapEnd; k++) {
      const isLast = k === gapEnd - 1;
      const share = span > 0 ? Math.round((span * weights[k - gapStart]) / Math.max(1, totalWeight)) : 0;
      const endMs = isLast ? effectiveWindowEnd : Math.min(effectiveWindowEnd, cursor + share);
      anchors[k] = { startMs: cursor, endMs: Math.max(cursor + 100, endMs), s: -1, e: -1 };
      cursor = endMs;
    }
  }

  // Post-pass: expand any under-spanned line (e.g. when LLM matched only the last word
  // and the previous/next line absorbed its start/end) by first using short adjacent silence
  // (<= 2.5s so real instrumental breaks stay untouched), then borrowing surplus time from a
  // bloated previous or next line so no line drags slow while its neighbor sprints by.
  for (let i = 0; i < n; i++) {
    const cur = anchors[i];
    if (!cur) continue;
    const minNatural = Math.min(4200, Math.max(1050, Math.round(refLines[i].length * medianMsPerChar * 0.90)));
    if (cur.endMs - cur.startMs < minNatural) {
      const prev = i > 0 ? anchors[i - 1] : null;
      const next = i + 1 < n ? anchors[i + 1] : null;
      const prevEnd = prev ? prev.endMs : 0;
      const nextStart = next ? next.startMs : songEndMs;

      // 1. Expand into short free gap before cur (never bridge an instrumental break > 2.5s)
      const gapBefore = cur.startMs - prevEnd;
      if (gapBefore > 120 && gapBefore <= 2500) {
        const pulledStart = Math.max(prevEnd + 100, cur.endMs - minNatural);
        cur.startMs = Math.min(cur.startMs, pulledStart);
      }
      // 2. Expand into short free gap after cur
      if (cur.endMs - cur.startMs < minNatural) {
        const gapAfter = nextStart - cur.endMs;
        if (gapAfter > 120 && gapAfter <= 2500) {
          cur.endMs = Math.max(cur.endMs, Math.min(nextStart - 100, cur.startMs + minNatural));
        }
      }
      // 3. Borrow surplus from bloated previous line
      if (cur.endMs - cur.startMs < minNatural && prev) {
        const prevNatural = Math.min(5200, Math.max(1200, Math.round(refLines[i - 1].length * medianMsPerChar * 1.05)));
        const prevSurplus = Math.max(0, (prev.endMs - prev.startMs) - prevNatural);
        if (prevSurplus > 150) {
          const borrow = Math.min(prevSurplus, minNatural - (cur.endMs - cur.startMs));
          prev.endMs -= borrow;
          cur.startMs = prev.endMs;
        }
      }
      // 4. Borrow surplus from bloated next line
      if (cur.endMs - cur.startMs < minNatural && next) {
        const nextNatural = Math.min(5200, Math.max(1200, Math.round(refLines[i + 1].length * medianMsPerChar * 1.05)));
        const nextSurplus = Math.max(0, (next.endMs - next.startMs) - nextNatural);
        if (nextSurplus > 150) {
          const borrow = Math.min(nextSurplus, minNatural - (cur.endMs - cur.startMs));
          next.startMs += borrow;
          cur.endMs = next.startMs;
        }
      }
    }
    // Smooth long fast lines (e.g. 55+ char rap lines) into a short trailing gap (< 2.5s) before next line
    // so the word sweep doesn't rush too fast and stall before the next line begins.
    if (refLines[i].length >= 55 && i + 1 < n && anchors[i + 1]) {
      const gapAfter = anchors[i + 1].startMs - cur.endMs;
      if (gapAfter > 300 && gapAfter <= 2500) {
        cur.endMs = anchors[i + 1].startMs - 150;
      }
    }
  }

  // Short-gap absorption: any dead gap between 150ms and 1800ms (too short to be an
  // instrumental break, too long to be invisible) causes the previous line to sit frozen
  // at 100% while starving the next line. Pull the next line earlier up to its natural
  // tempo, then close the remaining micro-gap so vocal flow is seamless.
  for (let i = 0; i + 1 < n; i++) {
    const a = anchors[i];
    const b = anchors[i + 1];
    if (!a || !b) continue;
    const gap = b.startMs - a.endMs;
    if (gap <= 150 || gap > 1800) continue;
    const bTarget = Math.min(4800, Math.max(1200, Math.round(refLines[i + 1].length * medianMsPerChar * 1.05)));
    const bNeed = Math.max(0, bTarget - (b.endMs - b.startMs));
    const giveToB = Math.min(gap, Math.max(Math.round(gap * 0.5), bNeed));
    b.startMs -= giveToB;
    a.endMs = b.startMs;
  }

  // Pairwise tempo-rebalance: if two contiguous lines (gap <= 300ms) have extreme speed
  // contrast (one bloated > 1.35x median tempo and its neighbor rushed < 0.85x median tempo),
  // shift their shared boundary proportionally by character length.
  for (let i = 0; i + 1 < n; i++) {
    const a = anchors[i];
    const b = anchors[i + 1];
    if (!a || !b) continue;
    if (b.startMs - a.endMs > 300) continue;
    const lenA = Math.max(4, refLines[i].length);
    const lenB = Math.max(4, refLines[i + 1].length);
    const rateA = (a.endMs - a.startMs) / lenA;
    const rateB = (b.endMs - b.startMs) / lenB;
    const fastRate = Math.min(rateA, rateB);
    const slowRate = Math.max(rateA, rateB);
    const extremeContrast =
      slowRate > medianMsPerChar * 1.35 &&
      (fastRate < medianMsPerChar * 0.85 || slowRate / Math.max(1, fastRate) >= 1.85);
    if (extremeContrast) {
      const totalSpan = b.endMs - a.startMs;
      const split = a.startMs + Math.round((totalSpan * lenA) / (lenA + lenB));
      if (split - a.startMs >= 800 && b.endMs - split >= 800) {
        a.endMs = split;
        b.startMs = split;
      }
    }
  }

  // Build final LyricLines preserving 100% of reference text + strictly monotonic timestamps.
  const result = [];
  let prevStartMs = 0;
  for (let i = 0; i < n; i++) {
    const text = refLines[i];
    const a = anchors[i];
    const startMs = Math.max(prevStartMs, Math.round(a.startMs));
    prevStartMs = startMs;
    const nextStart = i + 1 < n && anchors[i + 1] ? Math.max(startMs, Math.round(anchors[i + 1].startMs)) : songEndMs;
    const endMs = Math.max(
      startMs + 200,
      Math.min(Math.round(a.endMs), Math.max(startMs + 200, nextStart))
    );

    const origWords =
      a.s >= 0 && a.e >= a.s
        ? whisperWords.slice(a.s, a.e + 1).map((w) => ({
            startMs: w.startMs,
            durMs: Math.max(1, w.endMs - w.startMs),
            text: w.text,
          }))
        : [];
    const words = remapWordsToTiming(text, { startMs, endMs, words: origWords });
    result.push({ startMs, endMs, text, words });
  }
  return result;
}

async function callGroqTextPolish(env, prompt, lines) {
  if (!env.GROQ_API_KEY) {
    throw new Error("GROQ_API_KEY is not configured");
  }
  const models = ["openai/gpt-oss-120b", "qwen/qwen3.8-27b"];
  let lastErr = "Groq text polish failed";
  for (const model of models) {
    const resp = await fetch("https://api.groq.com/openai/v1/chat/completions", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${env.GROQ_API_KEY}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        model,
        temperature: 0.15,
        messages: [
          { role: "system", content: "Return ONLY a valid JSON array of strings with the exact same length as the input array. No markdown, no explanation." },
          { role: "user", content: prompt },
        ],
      }),
    });
    if (!resp.ok) {
      const errText = await resp.text();
      lastErr = `Groq ${model} HTTP ${resp.status}: ${errText.slice(0, 180)}`;
      continue;
    }
    const data = await resp.json();
    const rawText = String(data?.choices?.[0]?.message?.content || "").trim();
    const jsonStart = rawText.indexOf("[");
    const jsonEnd = rawText.lastIndexOf("]");
    if (jsonStart < 0 || jsonEnd <= jsonStart) {
      lastErr = `Groq ${model} returned non-array response`;
      continue;
    }
    const parsed = JSON.parse(rawText.slice(jsonStart, jsonEnd + 1));
    if (Array.isArray(parsed) && parsed.length === lines.length) {
      return parsed;
    }
    lastErr = `Groq ${model} line count mismatch`;
  }
  throw new Error(lastErr);
}

async function callGeminiPolish(env, title, artist, lines, description = "") {
  const texts = lines.map((l) => String(l.text || "").trim());
  const cleanTitle = String(title || "")
    .replace(/\s*[\(\[][^\)\]]*(?:parody|cover|official|mv|lyric|audio)[^\)\]]*[\)\]]/gi, "")
    .replace(/\s+/g, " ")
    .trim();

  const systemInstruction = [
    "Bạn là chuyên gia hiệu đính lời bài hát đa thể loại (Pop, Ballad, Rap, Indie, Remix, Nhạc chế, Việt/Anh).",
    "Nhiệm vụ: hiệu đính mảng dòng phụ đề ASR bị sai dấu thanh, sai phụ âm gần âm, phiên âm sai từ Anh/lóng hoặc lỗi viết hoa.",
    "Từ Anh/lóng hay bị ASR Việt nghe nhầm (chỉ dùng khi gần âm và hợp ngữ cảnh): var, scam, shisha, flex, flop, chill, lowkey, toxic, drama, public, fund, views, live, sorry, beat, flow, diss, beef, remix, vinahouse, lofi, parody, bóc phốt, bưng bô, sượng trân.",
    "Quy tắc BẮT BUỘC:",
    "1. KHỚP ÂM TIẾT & VẦN CUỐI (PHONETIC LOCK): Từ sửa lại PHẢI gần giống số âm tiết và nguyên âm/vần cuối của âm gốc (chỉ sửa dấu thanh, phụ âm gần âm, tách/ghép âm tiết hoặc khôi phục từ Anh/lóng đồng âm). Cấm bịa từ khác hẳn vần, cấm cắt bớt chữ, cấm tự che từ bằng dấu *.",
    "2. BÁM SÁT TIÊU ĐỀ BÀI HÁT: Giữ đúng từ khóa/tiếng lóng trong tiêu đề chính của bài hát ở các câu hát hoặc điệp khúc gần âm; không đổi tiếng lóng trong tiêu đề sang từ phổ thông.",
    "3. NGỮ CẢNH, ĐỘNG TỪ & PHÉP ĐỐI: Kiểm tra nghĩa trọn câu và câu liền kề (danh từ phải hợp động từ đi kèm; 2 vế song song phải cân xứng nghĩa; sửa từ tiếng Anh vô nghĩa về từ Việt gần âm nếu câu hoàn toàn là tiếng Việt). Không tự đổi từ tiếng Việt vốn đã có nghĩa hợp ngữ cảnh.",
    "4. ĐỐI CHIẾU ĐIỆP KHÚC LẶP LẠI: Tổng hợp mảnh đúng giữa các lần lặp điệp khúc gần âm trong bài để thống nhất 1 bản lời chuẩn cho mọi lần lặp.",
    "5. TÊN RIÊNG: Giữ nguyên và viết hoa tên người, nghệ danh, biệt danh, địa danh.",
    "6. ĐỊNH DẠNG TUYỆT ĐỐI: Đầu vào có đúng N phần tử thì đầu ra PHẢI có đúng N phần tử theo đúng thứ tự 1-1 (tuyệt đối KHÔNG gộp 2 phần tử thành 1, KHÔNG tách 1 phần tử thành 2). Viết hoa chữ cái đầu mỗi dòng, không đặt dấu chấm cuối dòng (giữ ? ! ... nếu hợp lý). Chỉ trả về mảng JSON các chuỗi.",
  ].join("\n");

  const userPayload = [
    `Bài hát: "${cleanTitle || title || ""}"`,
    `Nghệ sĩ/Kênh: "${artist || ""}"`,
    `Số phần tử bắt buộc: ${texts.length}`,
    JSON.stringify(texts),
  ].join("\n");

  const groqPrompt = `${systemInstruction}\n\n${userPayload}`;

  let parsed = null;
  let provider = "gemini";

  if (env.GEMINI_API_KEY) {
    const reqBody = JSON.stringify({
      systemInstruction: { parts: [{ text: systemInstruction }] },
      contents: [{ role: "user", parts: [{ text: userPayload }] }],
      safetySettings: [
        { category: "HARM_CATEGORY_HARASSMENT", threshold: "BLOCK_NONE" },
        { category: "HARM_CATEGORY_HATE_SPEECH", threshold: "BLOCK_NONE" },
        { category: "HARM_CATEGORY_SEXUALLY_EXPLICIT", threshold: "BLOCK_NONE" },
        { category: "HARM_CATEGORY_DANGEROUS_CONTENT", threshold: "BLOCK_NONE" },
      ],
      generationConfig: {
        temperature: 0.1,
        responseMimeType: "application/json",
      },
    });
    let resp;
    if (env.GEMINI_PROXY) {
      const id = env.GEMINI_PROXY.idFromName("us-wnam-v1");
      const stub = env.GEMINI_PROXY.get(id, { locationHint: "wnam" });
      resp = await stub.fetch("https://gemini-proxy/generate", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: reqBody,
      });
    } else {
      const url = `https://generativelanguage.googleapis.com/v1beta/models/${GEMINI_MODELS[0]}:generateContent?key=${encodeURIComponent(
        env.GEMINI_API_KEY
      )}`;
      resp = await fetch(url, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: reqBody,
      });
    }

    if (resp.ok) {
      const data = await resp.json();
      const parts = data?.candidates?.[0]?.content?.parts || [];
      const rawText = parts.map((p) => p.text || "").join("").trim();
      const jsonStart = rawText.indexOf("[");
      const jsonEnd = rawText.lastIndexOf("]");
      if (jsonStart >= 0 && jsonEnd > jsonStart) {
        const candidate = JSON.parse(rawText.slice(jsonStart, jsonEnd + 1));
        if (Array.isArray(candidate) && candidate.length === lines.length && candidate.every((x) => typeof x === "string")) {
          parsed = candidate;
        }
      }
    } else if (!env.GROQ_API_KEY) {
      const errText = await resp.text();
      throw new Error(`Gemini HTTP ${resp.status}: ${errText.slice(0, 200)}`);
    }
  }

  if (!parsed) {
    provider = "groq-llm";
    parsed = await callGroqTextPolish(env, groqPrompt, lines);
  }

  const mapped = lines.map((orig, idx) => {
    const polished = cleanPolishedLine(parsed[idx] || orig.text);
    const finalText = polished.length > 0 ? polished : String(orig.text || "");
    return {
      startMs: Number(orig.startMs) || 0,
      endMs: Math.max((Number(orig.startMs) || 0) + 300, Number(orig.endMs) || 0),
      text: finalText,
      words: remapWordsToTiming(finalText, orig),
    };
  });
  return { provider, lines: mapped };
}

async function callGroqWhisper(env, audioFile, language, promptText, model = GROQ_PODCAST_MODEL) {
  if (!env.GROQ_API_KEY) {
    throw new Error("GROQ_API_KEY is not configured");
  }
  const form = new FormData();
  form.append("file", audioFile, audioFile.name || "sample.mp3");
  form.append("model", model);
  form.append("response_format", "verbose_json");
  form.append("temperature", "0");
  form.append("timestamp_granularities[]", "word");
  form.append("timestamp_granularities[]", "segment");
  if (language && /^[a-z]{2}(-[A-Z]{2})?$/.test(language)) {
    form.append("language", language.slice(0, 2));
  }
  if (promptText) {
    form.append("prompt", String(promptText).slice(0, 400));
  }

  const resp = await fetch("https://api.groq.com/openai/v1/audio/transcriptions", {
    method: "POST",
    headers: {
      Authorization: `Bearer ${env.GROQ_API_KEY}`,
    },
    body: form,
  });

  if (!resp.ok) {
    const errText = await resp.text();
    throw new Error(`Groq HTTP ${resp.status}: ${errText.slice(0, 200)}`);
  }

  const data = await resp.json();
  const words = Array.isArray(data.words) ? data.words : [];
  const segments = Array.isArray(data.segments) ? data.segments : [];

  const cues = [];
  if (segments.length > 0) {
    for (const seg of segments) {
      const start = Number(seg.start) || 0;
      const end = Math.max(start + 0.1, Number(seg.end) || start + 0.5);
      const text = String(seg.text || "").trim();
      if (!text) continue;
      const noSpeechProb = Number(seg.no_speech_prob);
      const avgLogprob = Number(seg.avg_logprob);
      const compressionRatio = Number(seg.compression_ratio);
      const segWords = words
        .filter((w) => Number(w.start) >= start - 0.15 && Number(w.start) <= end + 0.15)
        .map((w) => {
          const ws = Math.max(0, Math.round((Number(w.start) || 0) * 1000));
          const we = Math.max(ws + 1, Math.round((Number(w.end) || 0) * 1000));
          return {
            startMs: ws,
            durMs: Math.max(1, we - ws),
            text: String(w.word || "").trim(),
          };
        })
        .filter((w) => w.text.length > 0);
      cues.push({
        start,
        end,
        text,
        timedWords: segWords,
        noSpeechProb: Number.isFinite(noSpeechProb) ? noSpeechProb : 0,
        avgLogprob: Number.isFinite(avgLogprob) ? avgLogprob : 0,
        compressionRatio: Number.isFinite(compressionRatio) ? compressionRatio : 1,
      });
    }
  } else if (words.length > 0) {
    const timedWords = words
      .map((w) => {
        const ws = Math.max(0, Math.round((Number(w.start) || 0) * 1000));
        const we = Math.max(ws + 1, Math.round((Number(w.end) || 0) * 1000));
        return { startMs: ws, durMs: Math.max(1, we - ws), text: String(w.word || "").trim() };
      })
      .filter((w) => w.text.length > 0);
    if (timedWords.length > 0) {
      const start = timedWords[0].startMs / 1000;
      const last = timedWords[timedWords.length - 1];
      const end = (last.startMs + last.durMs) / 1000;
      cues.push({
        start,
        end: Math.max(start + 0.2, end),
        text: timedWords.map((w) => w.text).join(" "),
        timedWords,
      });
    }
  }

  return {
    text: String(data.text || "").trim(),
    cues,
  };
}

function isWhisperHallucinationLine(rawText) {
  const text = String(rawText || "").trim();
  if (!text) return true;
  // Code / serial / numbered hallucinations on phonk/instrumental tracks (e.g., "XF-17", "XF-18", "A-12", "00:15")
  if (/^[A-Za-z]{0,4}[-_./:#]?\d{1,5}[A-Za-z]?$/.test(text)) return true;
  // Repeated punctuation or symbols only
  if (/^[\p{P}\p{S}\d\s]+$/u.test(text)) return true;
  // Known Whisper silence/outro hallucination boilerplate
  const lower = text.toLowerCase();
  const boilerplate = [
    "thank you for watching",
    "thanks for watching",
    "please subscribe",
    "like and subscribe",
    "subtitles by",
    "captions by",
    "amara.org",
    "mbc 뉴스",
    "ご視聴ありがとうございました",
    "cảm ơn các bạn đã theo dõi",
    "đăng ký kênh",
    "hãy subscribe",
  ];
  if (boilerplate.some((p) => lower.includes(p))) return true;
  return false;
}

function filterHallucinatedAsrCues(cues) {
  const input = Array.isArray(cues) ? cues : [];
  if (input.length === 0) return [];
  let droppedGarbage = 0;
  const kept = [];
  for (const cue of input) {
    const text = cleanPolishedLine(cue.text || "");
    const noSpeech = Number(cue.noSpeechProb || 0);
    const avgLogprob = Number(cue.avgLogprob || 0);
    const compression = Number(cue.compressionRatio || 1);
    const lowConfidence = noSpeech >= 0.72 || avgLogprob <= -1.25 || compression >= 2.5;
    if (!text || lowConfidence || isWhisperHallucinationLine(text)) {
      droppedGarbage++;
      continue;
    }
    const startMs = Math.max(0, Math.round((Number(cue.start) || 0) * 1000));
    const endMs = Math.max(startMs + 300, Math.round((Number(cue.end) || 0) * 1000));
    const words = Array.isArray(cue.timedWords) ? cue.timedWords : [];
    kept.push({ startMs, endMs, text, words });
  }
  // If >= 50% of Whisper cues were hallucinated codes/low-confidence noise, treat track as instrumental.
  if (input.length >= 4 && droppedGarbage / input.length >= 0.5) {
    return [];
  }
  // Check for excessive sequential/code-like or single-token gibberish remaining
  if (kept.length < 2) {
    return [];
  }
  const uniqueNorm = new Set(kept.map((l) => l.text.toLowerCase()));
  if (kept.length >= 6 && uniqueNorm.size <= 1) {
    return [];
  }
  return kept;
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const path = url.pathname.replace(/\/+$/, "") || "/";

    if (request.method === "GET" && path === "/health") {
      return jsonResponse({ ok: true, service: "spotube-lyrics-worker" });
    }

    if (!isAuthorized(request, env)) {
      return jsonResponse({ error: "Unauthorized" }, 401);
    }

    try {
      // 1. GET /lyrics/:key — shared persistent lyrics cache
      if (request.method === "GET" && path.startsWith("/lyrics/")) {
        const key = sanitizeKey(decodeURIComponent(path.slice("/lyrics/".length)));
        if (!key) return jsonResponse({ error: "Invalid key" }, 400);
        const cached = await env.LYRICS_KV.get(`lyrics:${key}`, "json");
        if (!cached) return jsonResponse({ error: "Not found" }, 404);
        return jsonResponse({ cached: true, ...cached });
      }

      // 2. POST /lyrics/polish — check KV first, otherwise polish via Gemini & persist forever
      if (request.method === "POST" && path === "/lyrics/polish") {
        const body = await request.json();
        const dryRun = body.dryRun === true;
        const key = sanitizeKey(body.key);
        const lines = Array.isArray(body.lines) ? body.lines : [];
        if ((!dryRun && !key) || lines.length === 0 || lines.length > 300) {
          return jsonResponse({ error: "Invalid payload" }, 400);
        }
        if (!dryRun) {
          const existing = await env.LYRICS_KV.get(`lyrics:${key}`, "json");
          if (existing && Array.isArray(existing.lines) && existing.lines.length > 0) {
            return jsonResponse({ cached: true, ...existing });
          }
        }

        const polished = await callGeminiPolish(env, body.title, body.artist, lines, body.description || "");
        const record = {
          key: key || "dry-run",
          title: String(body.title || ""),
          artist: String(body.artist || ""),
          provider: polished.provider,
          quality: "asr-polished",
          schemaVersion: 2,
          lines: polished.lines,
          updatedAt: new Date().toISOString(),
        };
        if (!dryRun) {
          await env.LYRICS_KV.put(`lyrics:${key}`, JSON.stringify(record));
        }
        return jsonResponse({ cached: false, dryRun, ...record });
      }

      // 2b. POST /lyrics/transcribe — full track audio -> Groq Whisper word timestamps ->
      //     (1) If referenceLyrics provided: forced-alignment preserving 100% original text (`quality: "ref-aligned"`)
      //     (2) Otherwise: Gemini/LLM polish (`quality: "asr-polished"`) -> KV forever
      if (request.method === "POST" && path === "/lyrics/transcribe") {
        const form = await request.formData();
        const key = sanitizeKey(form.get("key"));
        const aliasKey = sanitizeKey(form.get("aliasKey"));
        const title = String(form.get("title") || "");
        const artist = String(form.get("artist") || "");
        const language = typeof form.get("language") === "string" ? form.get("language") : "";
        const durationMs = Number(form.get("durationMs") || 0) || 0;
        const refLines = parseReferenceLines(form.get("referenceLyrics"));
        const hasReference = refLines.length >= 3;
        const file = form.get("file");
        if (!key || !file || typeof file === "string") {
          return jsonResponse({ error: "Missing key or audio file" }, 400);
        }
        if (file.size > 16 * 1024 * 1024) {
          return jsonResponse({ error: "Audio file too large (max 16MB)" }, 413);
        }

        const existing = await env.LYRICS_KV.get(`lyrics:${key}`, "json");
        if (existing && Array.isArray(existing.lines) && existing.lines.length > 0) {
          // Always return cached if it is already reference-aligned, or if this request has no reference lyrics to upgrade it.
          if (existing.quality === "ref-aligned" || !hasReference) {
            return jsonResponse({ cached: true, ...existing });
          }
        }

        const promptParts = [title, artist].filter(Boolean);
        if (hasReference) {
          promptParts.push(refLines.slice(0, 3).join(" "));
        }
        const whisperPrompt = promptParts.join(" - ").slice(0, 380);
        // Use faster turbo model when referenceLyrics are provided (we only need word timestamps, not pristine spelling).
        const whisperModel = hasReference ? GROQ_PODCAST_MODEL : GROQ_MUSIC_MODEL;
        const transcribed = await callGroqWhisper(env, file, language, whisperPrompt, whisperModel);

        // Path A: Reference-guided forced alignment (100% original text + Whisper word timestamps).
        if (hasReference) {
          const whisperWords = flattenWhisperWords(transcribed);
          if (whisperWords.length >= 4) {
            const aligned = await callLlmAlignIndices(env, title, artist, refLines, whisperWords);
            if (aligned && aligned.pairs) {
              const alignedLines = buildAlignedLinesFromIndices(refLines, whisperWords, aligned.pairs, durationMs);
              if (alignedLines.length > 0) {
                const record = {
                  key,
                  title,
                  artist,
                  provider: `ref-align+${aligned.provider}`,
                  quality: "ref-aligned",
                  schemaVersion: 2,
                  lines: alignedLines,
                  updatedAt: new Date().toISOString(),
                };
                await env.LYRICS_KV.put(`lyrics:${key}`, JSON.stringify(record));
                if (aliasKey && aliasKey !== key) {
                  await env.LYRICS_KV.put(`lyrics:${aliasKey}`, JSON.stringify({ ...record, key: aliasKey }));
                }
                return jsonResponse({ cached: false, ...record });
              }
            }
          }
          // If reference alignment failed and an older KV cache exists, preserve it rather than overwriting with raw ASR.
          if (existing && Array.isArray(existing.lines) && existing.lines.length > 0) {
            return jsonResponse({ cached: true, ...existing });
          }
        }

        const rawLines = filterHallucinatedAsrCues(transcribed.cues || []);

        if (rawLines.length === 0) {
          return jsonResponse({ error: "No vocals detected" }, 404);
        }

        let finalLines = rawLines;
        let provider = "groq-whisper";
        let quality = "asr-raw";
        if (rawLines.length <= 260) {
          try {
            const polished = await callGeminiPolish(env, title, artist, rawLines);
            if (polished?.lines?.length > 0) {
              finalLines = polished.lines;
              provider = `groq-whisper+${polished.provider}`;
              quality = "asr-polished";
            }
          } catch (_) {
            // Keep accurate Whisper lines even if text polish fails
          }
        }

        const record = {
          key,
          title,
          artist,
          provider,
          quality,
          schemaVersion: 2,
          lines: finalLines,
          updatedAt: new Date().toISOString(),
        };
        await env.LYRICS_KV.put(`lyrics:${key}`, JSON.stringify(record));
        return jsonResponse({ cached: false, ...record });
      }

      // 3. GET /podcast/offset/:episodeId — shared podcast alignment cache
      if (request.method === "GET" && path.startsWith("/podcast/offset/")) {
        const episodeId = sanitizeKey(decodeURIComponent(path.slice("/podcast/offset/".length)));
        if (!episodeId) return jsonResponse({ error: "Invalid episodeId" }, 400);
        const cached = await env.LYRICS_KV.get(`pod_offset:${episodeId}`, "json");
        if (!cached) return jsonResponse({ error: "Not found" }, 404);
        return jsonResponse({ cached: true, ...cached });
      }

      // 4. POST /podcast/offset/:episodeId — save verified podcast offset permanently
      if (request.method === "POST" && path.startsWith("/podcast/offset/")) {
        const episodeId = sanitizeKey(decodeURIComponent(path.slice("/podcast/offset/".length)));
        const body = await request.json();
        const offsetSec = Number(body.offsetSec);
        if (!episodeId || !Number.isFinite(offsetSec) || Math.abs(offsetSec) > 1800) {
          return jsonResponse({ error: "Invalid offset" }, 400);
        }
        const record = {
          episodeId,
          offsetSec,
          positionSec: Number.isFinite(Number(body.positionSec)) ? Number(body.positionSec) : 0,
          updatedAt: new Date().toISOString(),
        };
        await env.LYRICS_KV.put(`pod_offset:${episodeId}`, JSON.stringify(record));
        return jsonResponse({ ok: true, ...record });
      }

      // 5. POST /podcast/transcribe — transcribe short audio slice via Groq Whisper Large v3 Turbo
      if (request.method === "POST" && path === "/podcast/transcribe") {
        const form = await request.formData();
        const file = form.get("file");
        if (!file || typeof file === "string") {
          return jsonResponse({ error: "Missing audio file" }, 400);
        }
        if (file.size > 6 * 1024 * 1024) {
          return jsonResponse({ error: "Audio slice too large (max 6MB)" }, 413);
        }
        const language = form.get("language");
        const promptText = form.get("prompt");
        const result = await callGroqWhisper(
          env,
          file,
          typeof language === "string" ? language : "",
          typeof promptText === "string" ? promptText : ""
        );
        return jsonResponse(result);
      }

      return jsonResponse({ error: "Not found" }, 404);
    } catch (err) {
      return jsonResponse({ error: err?.message || "Internal error" }, 500);
    }
  },
};

