class PCMRecorder extends AudioWorkletProcessor {
    constructor() {
        super();
        this.buffer = new Float32Array(Math.round(sampleRate / 10));
        this.offset = 0;
        this.recording = true;
        this.port.onmessage = event => {
            if (event.data === 'stop') {
                this.recording = false;
                if (this.offset) {
                    const tail = this.buffer.slice(0, this.offset);
                    this.port.postMessage({ audio: tail.buffer }, [tail.buffer]);
                }
                this.port.postMessage({ stopped: true });
            }
        };
    }
    process(inputs) {
        if (!this.recording) return false;
        const channels = inputs[0];
        if (!channels?.length) return true;
        for (let index = 0; index < channels[0].length; index++) {
            let sample = 0;
            for (const channel of channels) sample += channel[index];
            this.buffer[this.offset++] = sample / channels.length;
            if (this.offset === this.buffer.length) {
                const audio = this.buffer;
                const length = audio.length;
                this.port.postMessage({ audio: audio.buffer }, [audio.buffer]);
                this.buffer = new Float32Array(length);
                this.offset = 0;
            }
        }
        return true;
    }
}
registerProcessor('vocaret-pcm', PCMRecorder);
