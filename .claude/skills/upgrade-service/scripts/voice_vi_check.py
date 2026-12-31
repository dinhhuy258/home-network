"""Round trip: VieNeu speaks Vietnamese sentences and TinyASR writes them down again.

Runs inside the `voice` guest with /opt/vieneu/.venv/bin/python and writes no files.
"""

import asyncio
import time

import numpy as np
from wyoming.asr import Transcribe, Transcript
from wyoming.audio import AudioChunk, AudioStart, AudioStop
from wyoming.client import AsyncTcpClient
from wyoming.info import Describe, Info
from wyoming.tts import SynthesizeChunk, SynthesizeStart, SynthesizeStop, SynthesizeVoice

VOICE = "Trúc Ly"
TEXTS = [
    "Đã bật đèn phòng khách. Nhiệt độ ngoài trời hiện tại là ba mươi hai độ.",
    "Tắt quạt phòng ngủ và đóng rèm cửa sổ.",
]


async def read(client):
    event = await asyncio.wait_for(client.read_event(), 30)
    if event is None or event.type == "error":
        raise SystemExit(f"CHECK-FAILED {event and event.data}")
    return event


async def speak(client, text):
    start, first, pcm, rate = time.time(), None, b"", 0
    await client.write_event(SynthesizeStart(voice=SynthesizeVoice(name=VOICE)).event())
    await client.write_event(SynthesizeChunk(text=text).event())
    await client.write_event(SynthesizeStop().event())
    while (event := await read(client)).type != "synthesize-stopped":
        if AudioChunk.is_type(event.type):
            first = first or time.time() - start
            chunk = AudioChunk.from_event(event)
            pcm, rate = pcm + chunk.audio, chunk.rate
    if not pcm:
        raise SystemExit("CHECK-FAILED no audio")
    return pcm, rate, first


def to_16k(pcm, rate):
    audio, step = np.frombuffer(pcm, "<i2").astype(float), rate / 16000
    audio = np.convolve(audio, np.ones(2) / 2, "same")
    return np.interp(np.arange(0, len(audio), step), np.arange(len(audio)), audio).astype("<i2").tobytes()


async def listen(client, pcm):
    await client.write_event(Transcribe(language="vi").event())
    await client.write_event(AudioStart(16000, 2, 1).event())
    for i in range(0, len(pcm), 2048):
        await client.write_event(AudioChunk(16000, 2, 1, pcm[i : i + 2048]).event())
    start = time.time()
    await client.write_event(AudioStop().event())
    while not Transcript.is_type((event := await read(client)).type):
        pass
    return Transcript.from_event(event).text, time.time() - start


async def main():
    async with AsyncTcpClient("127.0.0.1", 10210) as tts, AsyncTcpClient("127.0.0.1", 10301) as stt:
        await tts.write_event(Describe().event())
        voices = [v.name for v in Info.from_event(await read(tts)).tts[0].voices]
        print(f"voices: {len(voices)}, {VOICE}: {'found' if VOICE in voices else 'MISSING'}")
        for text in TEXTS:
            pcm, rate, first = await speak(tts, text)
            heard, took = await listen(stt, to_16k(pcm, rate))
            print(f"said:  {text}\nheard: {heard}")
            print(f"  first sound {first:.2f}s, {len(pcm) / 2 / rate:.1f}s of audio, transcribed in {took:.2f}s")
    print("CHECK-DONE")


asyncio.run(main())
