import asyncio
import io
import json
import struct
import urllib.error

import pytest

from g1preklad import ai
from g1preklad.ai import Heard, Interpreter, parse_replies
from g1preklad.app import Translator, similar
from g1preklad.audio import AudioSource
from g1preklad.glasses import BleGlasses, SimGlasses
from g1preklad import protocol as P


def loud(ms=100):
    n = 16 * ms
    return struct.pack(f"<{n}h", *([3000, -3000] * (n // 2)))


def quiet(ms=100):
    return b"\x00\x00" * (16 * ms)


class FakeSTT:
    """Vrací předem dané (text, jazyk, pravděpodobnost)."""
    def __init__(self, items):
        self.items = list(items)
        self.calls = []

    async def hear(self, pcm, language=None):
        self.calls.append(language)
        t, lang, p = self.items.pop(0) if self.items else ("", None, None)
        return Heard(t, language or lang, p)


TR = {"¿Hola, de dónde eres?": "Ahoj, odkud jsi?", "¿Te gusta Paraguay?": "Líbí se ti Paraguay?",
      "Where is the station?": "Kde je nádraží?"}

REPLIES = json.dumps({"replies": [
    {"kind": "ano", "text": "Sí, me gusta mucho.", "pron": "sí, me gusta mučo", "cs": "Ano, moc."},
    {"kind": "ne", "text": "No mucho, la verdad.", "pron": "no mučo, la verdad", "cs": "Moc ne."},
    {"kind": "otazka", "text": "¿Y a ti?", "pron": "i a ti", "cs": "A tobě?"}]})


FOLLOWUPS = json.dumps({"followups": [
    [{"text": "¿Y a ti te gusta Praga?", "pron": "i a ti te gusta praga", "meaning": "A tobě se líbí Praha?"},
     {"text": "¿Cuánto tiempo vives aquí?", "pron": "kuanto tjempo bives aki", "meaning": "Jak dlouho tu žiješ?"},
     {"text": "¿Qué me recomiendas visitar?", "pron": "ke me rekomjendas visitar", "meaning": "Co mi doporučíš?"}],
    [], []]})


class FakeLLM:
    def __init__(self):
        self.calls = []

    async def chat(self, system, user, max_tokens=400):
        self.calls.append((system, user))
        if "follow-up questions" in system:
            return FOLLOWUPS
        if "JSON" in system:
            return "Tady jsou návrhy:\n" + REPLIES
        last = user.rsplit("\n", 1)[-1]
        return TR.get(last, f"<{last}>")


class FakeSource(AudioSource):
    def __init__(self):
        self.q = asyncio.Queue()

    async def frames(self):
        while True:
            yield await self.q.get()


def make(cfg=None, items=()):
    g = SimGlasses(interactive=False, out=io.StringIO())
    src = FakeSource()
    llm = FakeLLM()
    cfg = cfg or {"translator": {"turn_end_s": 0.15, "native_language": "cs", "auto_cycle_s": 0,
                                  "reply_layout": "one"}}
    t = Translator(g, FakeSTT(items), Interpreter(llm, "cs"), cfg, source=src)
    return t, g, src, llm


async def speak(src, sentences=1, gap_ms=1000):
    for _ in range(sentences):
        for _ in range(8):
            await src.q.put(loud())
        for _ in range(gap_ms // 100):
            await src.q.put(quiet())
    await asyncio.sleep(0.05)


def test_parse_replies_with_noise():
    rs = parse_replies("blabla " + REPLIES + " konec")
    assert [r.kind for r in rs] == ["yes", "no", "question"]
    assert rs[0].meaning == "Ano, moc."
    assert rs[0].pron == "sí, me gusta mučo"
    assert parse_replies("nic") == []


def test_similar():
    assert similar("Sí, me gusta mucho.", "si me gusta mucho") > 0.9
    assert similar("Sí, me gusta mucho.", "Dónde está el baño") < 0.6


async def test_full_flow_spanish():
    t, g, src, llm = make(items=[("¿Hola, de dónde eres?", "es", 0.98),
                                 ("¿Te gusta Paraguay?", "es", 0.95)])
    await t.start()
    await speak(src, 1, gap_ms=900)     # první věta, krátká pauza (nedomluvil)
    await asyncio.sleep(0.05)
    assert "[ŠPANĚLŠTINA]\nAhoj, odkud jsi?" in g.screens[-1]   # jazyk u první věty
    await speak(src, 1, gap_ms=900)
    await asyncio.sleep(0.4)            # domluvil → návrhy
    screens = "\n".join(g.screens)
    assert "Ahoj, odkud jsi? Líbí se ti Paraguay?" in screens
    assert g.screens[-1] == "ANO 1/3: Ano, moc.\n> sí, me gusta mučo"
    await g.press("d")
    assert g.screens[-1].startswith("NE 2/3")
    await g.press("d")
    assert g.screens[-1].startswith("OTÁZKA 3/3")
    await g.press("a")
    assert g.screens[-1].startswith("NE 2/3")
    # kontext rozhovoru šel do LLM
    assert "Spanish" in llm.calls[-1][0] and "native Czech" in llm.calls[-1][0]
    await t.stop()


async def test_czech_ignored_and_own_reply_not_translated():
    t, g, src, llm = make(items=[("¿Te gusta Paraguay?", "es", 0.95),
                                 ("Dobře, tak jdeme.", "cs", 0.99),
                                 ("Si me gusta mucho", "es", 0.9)])
    await t.start()
    await speak(src, 1)
    await asyncio.sleep(0.4)
    assert g.screens[-1].startswith("ANO 1/3")
    await speak(src, 1)                  # česky → nic
    assert g.screens[-1].startswith("ANO 1/3")
    await speak(src, 1)                  # Tomáš přečetl návrh ANO → nabídnou se otázky
    assert g.screens[-1] == "ZEPTEJ SE 1/3: A tobě se líbí Praha?\n> i a ti te gusta praga?"
    await g.press("d")
    assert g.screens[-1].startswith("ZEPTEJ SE 2/3: Jak dlouho tu žiješ?")
    assert len([c for c in llm.calls if "JSON" not in c[0]]) == 1   # překládala se jen 1 věta
    fu = next(c for c in llm.calls if "follow-up questions" in c[0])
    assert "Sí, me gusta mucho." in fu[1] and "same question back" in fu[0]
    await t.stop()


async def test_language_switch_and_uncertain_detection():
    t, g, src, llm = make(items=[("¿Te gusta Paraguay?", "es", 0.95),
                                 ("Si", "pt", 0.4), ("Sí", "es", None),      # nejisté → znovu s es
                                 ("Where is the station?", "en", 0.97)])
    await t.start()
    await speak(src, 1)
    await speak(src, 1)
    assert t.stt.calls[1:3] == [None, "es"]
    assert t.lang == "es"
    await speak(src, 1)
    await asyncio.sleep(0.05)
    assert "[ANGLIČTINA]\nKde je nádraží?" in "\n".join(g.screens)
    await t.stop()


async def test_double_tap_new_conversation_and_pause():
    t, g, src, llm = make(items=[("¿Te gusta Paraguay?", "es", 0.95)])
    await t.start()
    await speak(src, 1)
    await asyncio.sleep(0.4)
    await g.press("aa")                  # zavřít návrhy
    assert g.screens[-1] == "Poslouchám…"
    await g.press("aa")                  # nový rozhovor
    assert t.lang is None
    await g.press("ttt")
    assert t.paused
    await t.stop()


async def test_no_replies_when_disabled():
    t, g, src, llm = make({"translator": {"turn_end_s": 0.1, "replies": False, "native_language": "cs"}},
                          items=[("¿Te gusta Paraguay?", "es", 0.95)])
    await t.start()
    await speak(src, 1)
    await asyncio.sleep(0.3)
    assert not any("JSON" in c[0] for c in llm.calls)
    await t.stop()


class SlowLLM(FakeLLM):
    async def chat(self, system, user, max_tokens=400):
        if "JSON" in system:
            await asyncio.sleep(0.4)
        return await super().chat(system, user, max_tokens)


async def _time_to_replies(prefetch):
    g = SimGlasses(interactive=False, out=io.StringIO())
    times = []
    orig = g._send_page

    async def rec(text, page, total):
        times.append((asyncio.get_running_loop().time(), text))
        await orig(text, page, total)
    g._send_page = rec
    src = FakeSource()
    llm = SlowLLM()
    t = Translator(g, FakeSTT([("¿Te gusta Paraguay?", "es", 0.95)]), Interpreter(llm),
                   {"translator": {"turn_end_s": 0.3, "prefetch_replies": prefetch, "native_language": "cs",
                                   "reply_layout": "one"}}, source=src)
    await t.start()
    await speak(src, 1, gap_ms=900)
    await asyncio.sleep(1.0)
    await t.stop()
    tr = next(ts for ts, x in times if "Líbí se ti" in x)
    rp = next(ts for ts, x in times if x.startswith("ANO 1/3"))
    n_reply_calls = sum("very short replies" in c[0] for c in llm.calls)
    return rp - tr, n_reply_calls


async def test_prefetch_makes_replies_faster():
    slow, _ = await _time_to_replies(False)
    fast, calls = await _time_to_replies(True)
    assert slow >= 0.65          # 0.3 s ticho + 0.4 s generování
    assert fast < 0.45           # odpovědi hotové už během ticha
    assert calls == 1            # nic se negeneruje dvakrát


EN_REPLIES = json.dumps({"replies": [
    {"kind": "yes", "text": "Sí, me gusta mucho.", "pron": "see, meh GOOS-tah MOO-choh", "meaning": "Yes, I really like it."},
    {"kind": "no", "text": "No mucho.", "pron": "noh MOO-choh", "meaning": "Not much."},
    {"kind": "question", "text": "¿Y a ti?", "pron": "ee ah TEE", "meaning": "And you?"}]})


class EnLLM(FakeLLM):
    async def chat(self, system, user, max_tokens=400):
        self.calls.append((system, user))
        return EN_REPLIES if "JSON" in system else "Do you like Paraguay?"


async def test_english_native_language():
    g = SimGlasses(interactive=False, out=io.StringIO())
    src = FakeSource()
    llm = EnLLM()
    t = Translator(g, FakeSTT([("¿Te gusta Paraguay?", "es", 0.95), ("I like it", "en", 0.99)]),
                   Interpreter(llm, "en"), {"translator": {"turn_end_s": 0.15}}, source=src)
    assert "en" in t.ignore                      # výchozí rodný jazyk = angličtina
    await t.start()
    assert g.screens[0].startswith("Translator → English")
    await speak(src, 1)
    await asyncio.sleep(0.4)
    assert "[SPANISH]\nDo you like Paraguay?" in "\n".join(g.screens)
    expected = ("+ Yes, I really like it.: see, meh GOOS-tah MOO-choh\n"
                "- Not much.: noh MOO-choh\n? And you?: ee ah TEE")
    assert g.screens[-1] == "\n".join(P.wrap(expected, g.chars_per_line))
    assert "native English speaker" in llm.calls[-1][0]
    await speak(src, 1)                          # angličtina se nepřekládá
    assert g.screens[-1].startswith("+ Yes, I really like it.")
    await t.stop()


def test_ui_fallback_and_endonyms():
    from g1preklad.i18n import Lang
    assert Lang("de").label("question") == "FRAGE"
    assert Lang("de").name("es") == "Español"
    assert Lang("ja").t("listening") == "Listening…"   # neznámý UI jazyk → angličtina
    assert Lang("cs").name("es") == "španělština"


async def test_followup_question_read_aloud_and_no_followups_fallback():
    t, g, src, llm = make(items=[("¿Te gusta Paraguay?", "es", 0.95),
                                 ("No mucho, la verdad", "es", 0.9)])
    await t.start()
    await speak(src, 1)
    await asyncio.sleep(0.4)
    await speak(src, 1)                  # přečetl NE – pro něj LLM otázky nemá → "Řekl jsi"
    assert g.screens[-1].startswith("Řekl jsi: Moc ne.")
    assert t.replies == [] and t.mode == "reply"
    await t.stop()


async def test_hands_free_auto_cycle():
    t, g, src, llm = make({"translator": {"turn_end_s": 0.1, "native_language": "cs",
                                          "auto_cycle_s": 0.12, "reply_layout": "one"}},
                          items=[("¿Te gusta Paraguay?", "es", 0.95)])
    await t.start()
    await speak(src, 1)
    await asyncio.sleep(0.7)
    heads = [x.split(":")[0] for x in g.screens if "/3" in x]
    assert heads[:4] == ["ANO 1/3", "NE 2/3", "OTÁZKA 3/3", "ANO 1/3"]   # samo, bez ťukání
    for _ in range(3):                                 # někdo mluví → střídání se zastaví
        await src.q.put(loud())
    await asyncio.sleep(0.05)
    n = len(g.screens)
    await asyncio.sleep(0.3)
    assert len(g.screens) == n
    await t.stop()


async def test_all_replies_at_once_default():
    t, g, src, llm = make({"translator": {"turn_end_s": 0.1, "native_language": "cs"}},
                          items=[("¿Te gusta Paraguay?", "es", 0.95),
                                 ("Si me gusta mucho", "es", 0.9)])
    assert t.reply_layout == "all"
    await t.start()
    await speak(src, 1)
    await asyncio.sleep(0.3)
    assert g.screens[-1] == ("+ Ano, moc.: sí, me gusta mučo\n"
                             "- Moc ne.: no mučo, la berdad\n"
                             "? A tobě?: i a ti?")
    n = len(g.screens)
    await asyncio.sleep(0.3)
    assert len(g.screens) == n                         # nic neskáče
    await speak(src, 1)                                # přečetl ANO → otázky, taky všechny najednou
    scr = g.screens[-1]
    assert len(P.wrap(scr, g.chars_per_line)) <= 5     # vše se vejde na jednu obrazovku
    # významy zůstávají vždy (bez nich nevím, co říkám) – radši méně možností než bez češtiny
    assert scr.count("? ") >= 2 and ": " in scr
    await t.stop()


def test_spanish_pronunciation_by_rules():
    from g1preklad.ai import pron_es_cs
    assert pron_es_cs("Tú también eres guapa.") == "tú tambjén eres guapa"   # no Czech word slips in
    assert pron_es_cs("¿Quieres una cerveza?") == "kjeres una serbesa?"
    assert pron_es_cs("Muchas gracias, muy bien. ¿Y tú?") == "mučas grasjas, muj bjen. i tú?"
    assert pron_es_cs("La gente aquí trabaja mucho") == "la chente akí trabacha mučo"


# ------------------------------------------------------------- protokol a spojení

def _joined(packets):
    return b"".join(p[9:] for p in packets).decode("utf-8")


def test_packets_never_cut_a_letter():
    text = "a" + "řčžš" * 40
    packets = P.text_packets(text, 1, 0, 1)
    assert len(packets) > 1 and all(len(p) <= 9 + P.MAX_CHUNK for p in packets)
    for p in packets:
        p[9:].decode("utf-8")                 # každý paket je sám o sobě čitelný
    assert _joined(packets) == text


def test_long_text_keeps_the_end_within_the_limit():
    sent = _joined(P.text_packets(" ".join(f"žluť{i}" for i in range(200)), 1, 0, 1))
    assert len(sent.encode()) <= P.MAX_TEXT_BYTES and sent.startswith("…") and sent.endswith("žluť199")


def test_service_commands_in_speech_are_harmless():
    assert P.safe_text("a #1@ b #cmd@23") == "a # 1@ b # cmd@23"
    assert P.safe_text("pokoj #12") == "pokoj #12"


class FakeClient:
    """BLE stranice, která všechno potvrdí."""
    def __init__(self):
        self.sent, self.notify, self.fail_connects = [], None, 0

    async def connect(self):
        if self.fail_connects:
            self.fail_connects -= 1
            raise OSError("mimo dosah")

    async def start_notify(self, _uuid, cb):
        self.notify = cb

    async def write_gatt_char(self, _uuid, data, response=False):
        self.sent.append(bytes(data))
        if data[0] != P.CMD_HEARTBEAT:
            self.notify(None, bytearray([data[0], P.RSP_OK]))

    async def disconnect(self): ...


async def connected():
    g = BleGlasses()
    g.TAP_CONFIRM_S = 0.05
    g.clients = {"L": FakeClient(), "R": FakeClient()}
    seen = []
    g.on_event(lambda ev: seen.append(ev.event))
    for side in ("L", "R"):
        await g._open(side)
    return g, seen


async def test_glasses_are_greeted_and_left_clean():
    g, _ = await connected()
    assert all(c.sent == [P.init()] for c in g.clients.values())
    await g.close()
    assert all(c.sent[-1] == P.clear_screen() for c in g.clients.values())


async def test_screen_closed_by_the_glasses_is_not_a_tap():
    g, seen = await connected()
    left, right = g.clients["L"].notify, g.clients["R"].notify
    left(None, bytearray([0xF5, 0x00])); right(None, bytearray([0xF5, 0x00]))      # skutečný dvojťuk, hlásí obě
    await asyncio.sleep(0.1)
    assert seen == [P.Event.DOUBLE_TAP]
    seen.clear(); g._last_event.clear()
    right(None, bytearray([0xF5, 0x07])); right(None, bytearray([0xF5, 0x00]))      # sundané brýle zavřely displej
    await asyncio.sleep(0.1)
    assert P.Event.DOUBLE_TAP not in seen
    left(None, bytearray([0xF5, 0x04])); right(None, bytearray([0xF5, 0x04]))      # trojťuk platí jednou
    await asyncio.sleep(0.05)
    assert seen.count(P.Event.TRIPLE_TAP) == 1


async def test_lost_temple_is_connected_again():
    g, _ = await connected()
    await g.show("Ahoj")
    await g.mic(True)
    lost = g.clients["R"]
    lost.sent.clear(); lost.fail_connects = 1
    await g._reconnect("R", pause=0.01)
    assert lost.sent[:2] == [P.init(), P.mic(True)] and lost.sent[-1].endswith("Ahoj".encode())


# ------------------------------------------------------------------------- API

def _http_error(code, headers=None):
    return urllib.error.HTTPError("https://x", code, "x", headers or {}, io.BytesIO(b'{"error": {"message": "x"}}'))


def _serve(monkeypatch, answers):
    calls = []

    def urlopen(req, timeout=0):
        calls.append(json.loads(req.data))
        a = answers.pop(0)
        if isinstance(a, Exception):
            raise a
        return io.BytesIO(json.dumps(a).encode())
    monkeypatch.setattr(ai.urllib.request, "urlopen", urlopen)
    monkeypatch.setattr(ai.time, "sleep", lambda s: None)
    monkeypatch.setenv("ANTHROPIC_API_KEY", "test")
    monkeypatch.setattr(ai.AnthropicLLM, "_always_thinks", set())
    return calls


OK = {"stop_reason": "end_turn", "content": [{"type": "text", "text": " Ahoj "}]}


def test_busy_api_gets_another_try(monkeypatch):
    calls = _serve(monkeypatch, [_http_error(529), urllib.error.URLError("reset"), OK])
    assert ai.AnthropicLLM("m")._run("s", "u", 300) == "Ahoj"
    assert len(calls) == 3


def test_errors_are_not_repeated(monkeypatch):
    for error in (_http_error(401), _http_error(429, {"retry-after": "60"})):
        calls = _serve(monkeypatch, [error, OK])
        with pytest.raises(RuntimeError):
            ai.AnthropicLLM("m")._run("s", "u", 300)
        assert len(calls) == 1
    _serve(monkeypatch, [{"stop_reason": "refusal", "content": []}])
    with pytest.raises(RuntimeError):
        ai.AnthropicLLM("m")._run("s", "u", 300)


async def test_api_error_details_stay_off_the_glasses():
    t, g, _, _ = make(items=[("¿Hola, de dónde eres?", "es", 0.9)])

    async def broken(*a, **k):
        raise RuntimeError("API 401: tajné podrobnosti")
    t.interp.translate = broken
    await t.start()
    t.queue.put_nowait(b"x")
    await asyncio.sleep(0.1)
    assert "Chyba" in g.screens[-1] and "401" not in g.screens[-1]
    await t.stop()
