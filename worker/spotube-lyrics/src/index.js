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
  let s = String(text || "").replace(/\s+/g, " ").trim();
  if (s.length > 1 && !s.endsWith("...") && /[.,;:]$/.test(s)) {
    s = s.slice(0, -1).trim();
  }
  return s;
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
      cues.push({ start, end, text, timedWords: segWords });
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
          lines: polished.lines,
          updatedAt: new Date().toISOString(),
        };
        if (!dryRun) {
          await env.LYRICS_KV.put(`lyrics:${key}`, JSON.stringify(record));
        }
        return jsonResponse({ cached: false, dryRun, ...record });
      }

      // 2b. POST /lyrics/transcribe — full track audio -> Groq Whisper word timestamps -> Gemini/LLM polish -> KV forever
      if (request.method === "POST" && path === "/lyrics/transcribe") {
        const form = await request.formData();
        const key = sanitizeKey(form.get("key"));
        const title = String(form.get("title") || "");
        const artist = String(form.get("artist") || "");
        const language = typeof form.get("language") === "string" ? form.get("language") : "";
        const file = form.get("file");
        if (!key || !file || typeof file === "string") {
          return jsonResponse({ error: "Missing key or audio file" }, 400);
        }
        if (file.size > 16 * 1024 * 1024) {
          return jsonResponse({ error: "Audio file too large (max 16MB)" }, 413);
        }

        const existing = await env.LYRICS_KV.get(`lyrics:${key}`, "json");
        if (existing && Array.isArray(existing.lines) && existing.lines.length > 0) {
          return jsonResponse({ cached: true, ...existing });
        }

        const whisperPrompt = [title, artist].filter(Boolean).join(" - ");
        const transcribed = await callGroqWhisper(env, file, language, whisperPrompt, GROQ_MUSIC_MODEL);
        const rawLines = (transcribed.cues || [])
          .map((cue) => {
            const startMs = Math.max(0, Math.round((Number(cue.start) || 0) * 1000));
            const endMs = Math.max(startMs + 300, Math.round((Number(cue.end) || 0) * 1000));
            const text = cleanPolishedLine(cue.text || "");
            const words = Array.isArray(cue.timedWords) ? cue.timedWords : [];
            return { startMs, endMs, text, words };
          })
          .filter((l) => l.text.length > 0);

        if (rawLines.length === 0) {
          return jsonResponse({ error: "No vocals detected" }, 404);
        }

        let finalLines = rawLines;
        let provider = "groq-whisper";
        if (rawLines.length <= 260) {
          try {
            const polished = await callGeminiPolish(env, title, artist, rawLines);
            if (polished?.lines?.length > 0) {
              finalLines = polished.lines;
              provider = `groq-whisper+${polished.provider}`;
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

