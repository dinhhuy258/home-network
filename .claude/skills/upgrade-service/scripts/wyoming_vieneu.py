"""Wyoming text-to-speech server for VieNeu-TTS v3 Nano."""

import argparse
import asyncio
import logging

import numpy as np
from sentence_stream import SentenceBoundaryDetector
from vieneu import Vieneu
from wyoming.audio import AudioChunk, AudioStart, AudioStop
from wyoming.error import Error
from wyoming.event import Event
from wyoming.info import Attribution, Describe, Info, TtsProgram, TtsVoice
from wyoming.server import AsyncEventHandler, AsyncServer
from wyoming.tts import (
    Synthesize,
    SynthesizeChunk,
    SynthesizeStart,
    SynthesizeStop,
    SynthesizeStopped,
)

_LOGGER = logging.getLogger("wyoming_vieneu")

RATE = 24000
WIDTH = 2
CHANNELS = 1
CHUNK_BYTES = 2048 * WIDTH
FORMAT = {"rate": RATE, "width": WIDTH, "channels": CHANNELS}
REGIONS = {"Bắc": "northern", "Trung": "central", "Nam": "southern"}


class Synthesizer:
    """Shared Nano model. It speaks one sentence at a time."""

    def __init__(self, voice: str, steps: int) -> None:
        self.tts = Vieneu(mode="v3nano", steps=steps)
        self.voices = [name for _, name in self.tts.list_preset_voices()]
        if voice not in self.voices:
            raise SystemExit(f"Unknown voice '{voice}'. Available: {self.voices}")
        self.default_voice = voice
        self.lock = asyncio.Lock()
        self.speak("Xin chào.", voice)  # Warm up, so the first reply is not slower.

    def describe(self, name: str) -> str:
        preset = self.tts.get_preset_voice(name)
        parts = preset["description"].split(" · ")
        region = REGIONS.get(parts[1]) if len(parts) > 1 else None
        return f"{name} ({', '.join(p for p in (preset['gender'], region) if p)})"

    def speak(self, text: str, voice: str) -> bytes:
        audio = np.asarray(self.tts.infer(text, voice=voice, sway=-1)).reshape(-1)
        return (np.clip(audio, -1.0, 1.0) * 32767).astype("<i2").tobytes()

    async def synthesize(self, text: str, voice: str) -> bytes:
        async with self.lock:
            return await asyncio.to_thread(self.speak, text, voice)


class Handler(AsyncEventHandler):
    """Handles one client connection."""

    def __init__(self, synth: Synthesizer, info: Event, silence: float, *args) -> None:
        super().__init__(*args)
        self.synth = synth
        self.info = info
        self.silence = bytes(int(RATE * silence) * WIDTH * CHANNELS)
        self.streaming = False
        self.begin(None)

    def begin(self, voice) -> None:
        """Reset the state for a new reply."""
        self.sentences = SentenceBoundaryDetector()
        self.started = False
        self.voice = self.synth.default_voice
        if voice is not None and voice.name:
            if voice.name in self.synth.voices:
                self.voice = voice.name
            else:
                _LOGGER.warning("Unknown voice %r, using %s", voice.name, self.voice)

    async def handle_event(self, event: Event) -> bool:
        try:
            await self.process(event)
            return True
        except ConnectionError:
            return False  # The client hung up, for example when a reply is interrupted.
        except Exception as err:
            _LOGGER.exception("Synthesis failed")
            await self.write_event(Error(text=str(err), code=type(err).__name__).event())
            return False

    async def process(self, event: Event) -> None:
        if Describe.is_type(event.type):
            await self.write_event(self.info)
        elif SynthesizeStart.is_type(event.type):
            self.streaming = True
            self.begin(SynthesizeStart.from_event(event).voice)
        elif SynthesizeChunk.is_type(event.type):
            await self.add_text(SynthesizeChunk.from_event(event).text)
        elif SynthesizeStop.is_type(event.type):
            await self.finish()
            await self.write_event(SynthesizeStopped().event())
            self.streaming = False
        elif Synthesize.is_type(event.type) and not self.streaming:
            # Inside a stream this event only repeats the full text, so it is ignored there.
            request = Synthesize.from_event(event)
            self.begin(request.voice)
            await self.add_text(request.text)
            await self.finish()

    async def add_text(self, text: str) -> None:
        for sentence in self.sentences.add_chunk(text):
            # The pause pushes the last word out of the player's buffer before the next sentence.
            await self.say(sentence, self.silence)

    async def finish(self) -> None:
        await self.say(self.sentences.finish())
        await self.write_event(AudioStop().event())

    async def say(self, sentence: str, silence: bytes = b"") -> None:
        text = " ".join(sentence.split())
        if not any(c.isalnum() for c in text):
            return
        audio = await self.synth.synthesize(text, self.voice)
        if not audio:
            return
        audio += silence
        if not self.started:
            await self.write_event(AudioStart(**FORMAT).event())
            self.started = True
        for i in range(0, len(audio), CHUNK_BYTES):
            await self.write_event(AudioChunk(audio=audio[i : i + CHUNK_BYTES], **FORMAT).event())


def build_info(synth: Synthesizer) -> Info:
    source = {
        "attribution": Attribution(name="pnnbao97", url="https://github.com/pnnbao97/VieNeu-TTS"),
        "installed": True,
        "version": None,
    }
    voices = [
        TtsVoice(name=name, description=synth.describe(name), languages=["vi"], **source)
        for name in synth.voices
    ]
    return Info(
        tts=[
            TtsProgram(
                name="vieneu",
                description="VieNeu-TTS v3 Nano",
                voices=voices,
                supports_synthesize_streaming=True,
                **source,
            )
        ]
    )


async def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--uri", default="tcp://0.0.0.0:10210")
    parser.add_argument("--voice", default="Adam", help="voice used when the client names none")
    parser.add_argument("--steps", type=int, default=8, help="more steps sound smoother but take longer")
    parser.add_argument("--sentence-silence", type=float, default=0.6, help="seconds between sentences")
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO)

    synth = Synthesizer(args.voice, args.steps)
    info = build_info(synth).event()
    _LOGGER.info("Ready on %s with %d voices", args.uri, len(synth.voices))
    await AsyncServer.from_uri(args.uri).run(
        lambda reader, writer: Handler(synth, info, args.sentence_silence, reader, writer)
    )


if __name__ == "__main__":
    asyncio.run(main())
