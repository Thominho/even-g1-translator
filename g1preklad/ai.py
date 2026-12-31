"""Přepis řeči s detekcí jazyka (Whisper) a překlad + návrhy odpovědí (LLM: Anthropic / OpenAI / Ollama)."""
from __future__ import annotations

import asyncio
import io
import json
import logging
import os
import re
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import wave
from dataclasses import dataclass

from .audio import SAMPLE_RATE
from .i18n import KIND_ALIASES, english_name

log = logging.getLogger("g1preklad.ai")

# OpenAI verbose_json vrací anglický název jazyka
_EN_NAMES = {"english": "en", "spanish": "es", "german": "de", "french": "fr", "italian": "it",
             "portuguese": "pt", "polish": "pl", "slovak": "sk", "russian": "ru",
             "ukrainian": "uk", "dutch": "nl", "hungarian": "hu", "czech": "cs",
             "romanian": "ro", "croatian": "hr", "greek": "el", "turkish": "tr",
             "swedish": "sv", "japanese": "ja", "chinese": "zh", "korean": "ko",
             "arabic": "ar", "danish": "da", "norwegian": "no", "finnish": "fi"}


@dataclass
class Heard:
    text: str
    lang: str | None
    prob: float | None = None


def _env(name: str | None) -> str:
    if not name:
        return "none"
    v = os.environ.get(name, "")
    if not v:
        raise SystemExit(f"Chybí proměnná prostředí {name} (API klíč).")
    return v


RETRY_DELAYS = (0.4, 1.2)       # čekání před 2. a 3. pokusem – živý rozhovor déle čekat nemůže
MAX_RETRY_AFTER = 3.0


def _send(req: urllib.request.Request, timeout: float = 60) -> dict:
    """Pošle požadavek; přetížená služba nebo přerušené spojení dostane další pokus."""
    for delay in (*RETRY_DELAYS, None):
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return json.loads(r.read())
        except urllib.error.HTTPError as e:
            if delay is None or not (e.code in (408, 409, 429) or e.code >= 500):
                raise
            try:
                wait = float(e.headers.get("retry-after") or 0)
            except ValueError:
                wait = 0
            if wait > MAX_RETRY_AFTER:
                raise
            log.warning("služba vrátila %s – zkouším znovu", e.code)
            time.sleep(max(delay, wait))
        except (urllib.error.URLError, ConnectionError) as e:
            if delay is None or isinstance(getattr(e, "reason", None), TimeoutError):
                raise
            log.warning("spojení selhalo (%s) – zkouším znovu", e)
            time.sleep(delay)
    raise AssertionError("nedosažitelné")


def _post_json(url: str, payload: dict, headers: dict, timeout: float = 60) -> dict:
    return _send(urllib.request.Request(url, data=json.dumps(payload).encode(), method="POST",
                                        headers={"Content-Type": "application/json", **headers}), timeout)


def _base(url: str) -> str:
    """Adresa služby; mimo tento počítač jen šifrovaně – jde tudy klíč i obsah rozhovoru."""
    u = urllib.parse.urlparse(url)
    if u.scheme != "https" and u.hostname not in ("localhost", "127.0.0.1", "::1"):
        log.warning("base_url %s není https – klíč i rozhovor půjdou sítí nešifrovaně", url)
    return url.rstrip("/")


def _f32(pcm: bytes):
    import numpy as np
    return np.frombuffer(pcm, dtype=np.int16).astype(np.float32) / 32768.0


# ================================================================== přepis

class MlxWhisper:
    """Offline, Apple Silicon. Model 'small' zvládá jazyky slušně, 'large-v3-turbo' výborně."""

    def __init__(self, model: str = "mlx-community/whisper-large-v3-turbo"):
        try:
            import mlx_whisper  # noqa: F401
        except ImportError as e:  # pragma: no cover
            raise SystemExit("Chybí mlx-whisper: pip install mlx-whisper") from e
        self.model = model

    def _run(self, pcm: bytes, language: str | None) -> Heard:
        import mlx_whisper
        r = mlx_whisper.transcribe(_f32(pcm), path_or_hf_repo=self.model, language=language)
        return Heard((r.get("text") or "").strip(), r.get("language"))

    async def hear(self, pcm: bytes, language: str | None = None) -> Heard:
        return await asyncio.to_thread(self._run, pcm, language)


class FasterWhisper:
    def __init__(self, model: str = "small"):
        try:
            from faster_whisper import WhisperModel
        except ImportError as e:  # pragma: no cover
            raise SystemExit("Chybí faster-whisper: pip install faster-whisper") from e
        self.model = WhisperModel(model, device="cpu", compute_type="int8")

    def _run(self, pcm: bytes, language: str | None) -> Heard:
        segs, info = self.model.transcribe(_f32(pcm), language=language, beam_size=1,
                                           vad_filter=True)
        text = " ".join(s.text.strip() for s in segs).strip()
        return Heard(text, info.language, info.language_probability)

    async def hear(self, pcm: bytes, language: str | None = None) -> Heard:
        return await asyncio.to_thread(self._run, pcm, language)


class OpenAIWhisper:
    def __init__(self, model: str = "whisper-1", api_key_env: str = "OPENAI_API_KEY",
                 base_url: str = "https://api.openai.com/v1"):
        self.model, self.key = model, _env(api_key_env)
        self.url = _base(base_url) + "/audio/transcriptions"

    def _run(self, pcm: bytes, language: str | None) -> Heard:
        bio = io.BytesIO()
        with wave.open(bio, "wb") as w:
            w.setnchannels(1), w.setsampwidth(2), w.setframerate(SAMPLE_RATE), w.writeframes(pcm)
        b = uuid.uuid4().hex
        fields = {"model": self.model, "response_format": "verbose_json"}
        if language:
            fields["language"] = language
        body = b"".join(f"--{b}\r\nContent-Disposition: form-data; name=\"{k}\"\r\n\r\n{v}\r\n"
                        .encode() for k, v in fields.items())
        body += (f"--{b}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\n"
                 f"Content-Type: audio/wav\r\n\r\n").encode() + bio.getvalue() + f"\r\n--{b}--\r\n".encode()
        req = urllib.request.Request(self.url, data=body, method="POST", headers={
            "Authorization": f"Bearer {self.key}", "Content-Type": f"multipart/form-data; boundary={b}"})
        d = _send(req)
        lang = (d.get("language") or "").lower()
        return Heard((d.get("text") or "").strip(), _EN_NAMES.get(lang, lang or None))

    async def hear(self, pcm: bytes, language: str | None = None) -> Heard:
        return await asyncio.to_thread(self._run, pcm, language)


def make_stt(cfg: dict):
    kind = cfg.get("backend", "mlx-whisper")
    if kind == "mlx-whisper":
        return MlxWhisper(cfg.get("model", "mlx-community/whisper-large-v3-turbo"))
    if kind == "faster-whisper":
        return FasterWhisper(cfg.get("model", "small"))
    if kind == "openai":
        return OpenAIWhisper(cfg.get("model", "whisper-1"), cfg.get("api_key_env", "OPENAI_API_KEY"))
    raise SystemExit(f"Neznámý STT backend: {kind}")


# ===================================================================== LLM

class AnthropicLLM:
    def __init__(self, model: str, api_key_env: str = "ANTHROPIC_API_KEY"):
        if not model:
            raise SystemExit("V config.toml chybí [llm] model (ID modelu podle dokumentace poskytovatele).")
        self.model, self.key = model, _env(api_key_env)

    _always_thinks: set[str] = set()

    def _run(self, system: str, user: str, max_tokens: int) -> str:
        # newer models think by default (slower, and thinking eats max_tokens) → off where allowed
        off = self.model not in self._always_thinks
        body = {"model": self.model, "system": system,
                "max_tokens": max_tokens if off else max(max_tokens * 4, 4000),
                "messages": [{"role": "user", "content": user}]}
        if off:
            body["thinking"] = {"type": "disabled"}
        else:
            body["output_config"] = {"effort": "low"}   # přemýšlí vždycky → aspoň krátce
        try:
            r = _post_json("https://api.anthropic.com/v1/messages", body,
                           {"x-api-key": self.key, "anthropic-version": "2023-06-01"})
        except urllib.error.HTTPError as e:
            msg = e.read().decode("utf-8", "replace")
            if off and e.code == 400 and "thinking" in msg.lower():
                self._always_thinks.add(self.model)
                return self._run(system, user, max_tokens)
            raise RuntimeError(f"Anthropic API {e.code}: {msg[:300]}") from e
        if r.get("stop_reason") == "refusal":
            raise RuntimeError("Model tuto větu odmítl přeložit.")
        return "".join(b.get("text", "") for b in r.get("content", [])
                       if b.get("type", "text") == "text").strip()

    async def chat(self, system: str, user: str, max_tokens: int = 400) -> str:
        return await asyncio.to_thread(self._run, system, user, max_tokens)


class OpenAICompat:
    """OpenAI nebo lokální Ollama (offline): base_url = http://localhost:11434/v1"""

    def __init__(self, model: str, base_url: str, api_key_env: str | None = None):
        self.model, self.key = model, _env(api_key_env)
        self.url = _base(base_url) + "/chat/completions"

    def _run(self, system: str, user: str, max_tokens: int) -> str:
        r = _post_json(self.url, {"model": self.model, "max_tokens": max_tokens, "messages": [
            {"role": "system", "content": system}, {"role": "user", "content": user}]},
            {"Authorization": f"Bearer {self.key}"})
        return r["choices"][0]["message"]["content"].strip()

    async def chat(self, system: str, user: str, max_tokens: int = 400) -> str:
        return await asyncio.to_thread(self._run, system, user, max_tokens)


def make_llm(cfg: dict):
    kind = cfg.get("backend", "anthropic")
    if kind == "anthropic":
        return AnthropicLLM(cfg.get("model") or "claude-haiku-5-5", cfg.get("api_key_env", "ANTHROPIC_API_KEY"))
    if kind == "ollama":
        return OpenAICompat(cfg.get("model", "qwen2.5:7b"),
                            cfg.get("base_url", "http://localhost:11434/v1"), None)
    if kind == "openai":
        return OpenAICompat(cfg.get("model", "gpt-4o-mini"), cfg.get("base_url", "https://api.openai.com/v1"),
                            cfg.get("api_key_env", "OPENAI_API_KEY"))
    raise SystemExit(f"Neznámý LLM backend: {kind}")


# ============================================================ translation & replies

@dataclass
class Reply:
    kind: str      # "yes" | "no" | "question"
    text: str      # in the speaker's language
    pron: str      # pronunciation written with the native language's spelling
    meaning: str   # meaning in the native language


TRANSLATE_SYS = (
    "You translate live speech into {native} for subtitles in smart glasses. Return ONLY the "
    "{native} translation – natural, concise, no quotes, no comments. If the transcript is "
    "garbled, translate the most likely meaning.")

REPLY_SYS = (
    "The user is a native {native} speaker who does not speak {lang}. Someone has just spoken to "
    "them in {lang}. Suggest 3 very short replies IN {lang} that the user can read out loud:\n"
    "1. \"yes\" – positive / agreement / thanks (whatever fits),\n"
    "2. \"no\" – negative / polite refusal,\n"
    "3. \"question\" – a follow-up question on the topic, OR a request to repeat more slowly if "
    "the speech made no sense.\n"
    "If they asked several things, every reply must answer ALL of them briefly in one go "
    "(e.g. \"Gladly! I finish at five.\"). Max 8 words per reply, simple vocabulary. "
    "For each add a pronunciation guide written with "
    "{native} spelling conventions, so a {native} speaker reading it naturally sounds right, and "
    "its meaning in {native} (all three must fit on a tiny display). Replies must be natural, polite things a real person would say here.\n"
    "The pronunciation guide respells exactly the words of \"text\", one by one – it never translates a word or swaps it for a {native} word.\n"
    "The \"meaning\" must sound like a native {native} speaker would naturally say the same thing in this situation – idiomatic and correct, never a word-for-word calque (e.g. Spanish \"¿Qué tal el día?\" is \"How's your day going?\", not \"How is the day?\"). Short (up to 5 words), no full stop at the end.\n"
    "Return ONLY JSON: {{\"replies\": [{{\"kind\": \"yes\", \"text\": \"...\", \"pron\": \"...\", "
    "\"meaning\": \"...\"}}, ...]}}")


FOLLOWUP_SYS = (
    "The user is a native {native} speaker talking with someone in {lang}, which the user does not "
    "speak. The other person just said something and the user will answer with ONE of the replies "
    "listed below. For EACH reply, suggest 3 short follow-up questions IN {lang} the user can ask "
    "right after answering, to keep the conversation going:\n"
    "1. if the other person asked the user a question, ask the same question back (e.g. 'And you?'); "
    "otherwise a natural reaction question,\n"
    "2.–3. other sensible, friendly questions on the topic.\n"
    "Each max 5 words, simple vocabulary, with a pronunciation guide in {native} spelling "
    "conventions and the meaning in {native} (they must fit on a tiny display). Questions must be natural and make sense in this conversation.\n"
    "Perspective: these are questions the USER asks the OTHER person – about them, their plans or the topic. "
    "The pronunciation guide respells exactly the words of \"text\", one by one – it never translates a word or swaps it for a {native} word.\n"
    "Never a question the other person would ask the user, never about what the user just said about "
    "themselves (if the user says \"I'm tired\", do NOT suggest \"Why are you tired?\"). Don't repeat a question the user just asked.\n"
    "The \"meaning\" must sound like a native {native} speaker would naturally say the same thing in this situation – idiomatic and correct, never a word-for-word calque (e.g. Spanish \"¿Qué tal el día?\" is \"How's your day going?\", not \"How is the day?\"). Short (up to 5 words), no full stop at the end.\n"
    "Return ONLY JSON: {{\"followups\": [[{{\"text\": \"...\", \"pron\": \"...\", \"meaning\": \"...\"}}, "
    "...3 items], ...one list per reply, in the same order]}}")


def pron_es_cs(text: str) -> str:
    """Spanish read with Czech spelling ("¿Quieres una cerveza?" → "kjeres una serbesa?").
    Spanish spelling is regular, so rules beat the model, which sometimes slips in a Czech word."""
    vowels, front = set("aeiouáéíóúü"), set("eiéí")
    s = [c for c in text.lower() if c not in "¿¡"]
    at = lambda k: s[k] if 0 <= k < len(s) else ""
    out, i = [], 0
    while i < len(s):
        c, n, p = s[i], at(i + 1), at(i - 1)
        step = 1
        if c == "[":                                   # a placeholder ("[čas]") stays as written
            close = s.index("]", i) if "]" in s[i:] else len(s) - 1
            out.append("".join(s[i:close + 1])); i = close + 1
            continue
        if c == "c":
            if n == "h": out.append("č"); step = 2
            else: out.append("s" if n in front and n else "k")
        elif c == "q":
            out.append("k"); step = 2 if n == "u" else 1
        elif c == "g":
            if n == "u" and at(i + 2) and at(i + 2) in front: out.append("g"); step = 2
            elif n == "ü": out.append("gu"); step = 2
            else: out.append("ch" if n and n in front else "g")
        elif c == "j": out.append("ch")
        elif c == "h": pass
        elif c == "l":
            if n == "l": out.append("j"); step = 2
            else: out.append("l")
        elif c == "r":
            out.append("r"); step = 2 if n == "r" else 1
        elif c in "zvñxwü" and c:
            out.append({"z": "s", "v": "b", "ñ": "ň", "x": "ks", "w": "u", "ü": "u"}[c])
        elif c == "y":
            out.append("j" if (p.isalpha() if p else False) or (n.isalpha() if n else False) else "i")
        elif c == "i":
            out.append("j" if n and n in vowels and n != "i" else "i")
        else:
            out.append(c)
        i += step
    return "".join(out).strip().rstrip(".")


def respell(replies, native: str, lang: str | None):
    if native != "Czech" or not (lang or "").startswith("es"):
        return replies
    for r in replies:
        if not any(ch.isdigit() for ch in r.text):
            r.pron = pron_es_cs(r.text)
    return replies


def _reply_from(d: dict, kind: str = "") -> Reply | None:
    if not isinstance(d, dict) or not d.get("text"):
        return None
    return Reply(kind, str(d["text"]).strip(), str(d.get("pron", "")).strip(),
                 str(d.get("meaning", d.get("cs", ""))).strip())


def parse_followups(raw: str, n: int) -> list[list[Reply]]:
    m = re.search(r"\{.*\}", raw, re.S)
    try:
        data = json.loads(m.group(0)) if m else {}
    except json.JSONDecodeError:
        data = {}
    out: list[list[Reply]] = []
    for group in (data.get("followups") or [])[:n]:
        items = [r for r in (_reply_from(d, "ask") for d in (group or [])[:3]) if r]
        out.append(items)
    return out + [[] for _ in range(n - len(out))]


def parse_replies(raw: str) -> list[Reply]:
    m = re.search(r"\{.*\}", raw, re.S)
    if not m:
        return []
    try:
        data = json.loads(m.group(0))
    except json.JSONDecodeError:
        return []
    out = []
    for r in data.get("replies", [])[:3]:
        if isinstance(r, dict) and r.get("text"):
            kind = KIND_ALIASES.get(str(r.get("kind", "")).lower(), str(r.get("kind", "")).lower())
            out.append(Reply(kind, str(r["text"]).strip(), str(r.get("pron", "")).strip(),
                             str(r.get("meaning", r.get("cs", ""))).strip()))
    return out


class Interpreter:
    def __init__(self, llm, native: str = "en"):
        self.llm = llm
        self.native = english_name(native)

    async def translate(self, text: str, lang: str | None, context: list[str]) -> str:
        user = ""
        if context:
            user += "Earlier sentences (context only, do not translate):\n" + "\n".join(context[-4:]) + "\n\n"
        user += f"Language: {english_name(lang)}\nTranslate into {self.native}:\n{text}"
        out = await self.llm.chat(TRANSLATE_SYS.format(native=self.native), user, 300)
        return out.strip().strip('"„“')

    async def replies(self, turn: str, lang: str | None, context: list[str]) -> list[Reply]:
        user = ""
        if context:
            user += "Conversation so far:\n" + "\n".join(context[-8:]) + "\n\n"
        user += f"They just said:\n{turn}"
        sys = REPLY_SYS.format(native=self.native, lang=english_name(lang))
        return respell(parse_replies(await self.llm.chat(sys, user, 500)), self.native, lang)

    async def followups(self, turn: str, lang: str | None, context: list[str],
                        replies: list[Reply]) -> list[list[Reply]]:
        user = ""
        if context:
            user += "Conversation so far:\n" + "\n".join(context[-8:]) + "\n\n"
        user += f"They just said:\n{turn}\n\nThe user's possible replies:\n"
        user += "\n".join(f"{i + 1}. {r.text}" for i, r in enumerate(replies))
        sys = FOLLOWUP_SYS.format(native=self.native, lang=english_name(lang))
        return [respell(g, self.native, lang) for g in parse_followups(await self.llm.chat(sys, user, 900), len(replies))]
