import { BufferedAudio, sonioxConfiguration, endpoints } from './core.js';

export class SonioxStream {
    constructor(settings, sampleRate, transcript, changed, failed, { Socket = WebSocket, openTimeout = 10000, finishTimeout = 8000 } = {}) {
        this.transcript = transcript;
        this.changed = changed;
        this.failed = failed;
        this.finishTimeout = finishTimeout;
        this.maxBufferedBytes = sampleRate * 4 * 3;
        this.pending = new BufferedAudio(this.maxBufferedBytes);
        this.stopping = false;
        this.closed = false;
        this.error = null;
        this.socket = new Socket(endpoints[settings.region]);
        this.opened = new Promise((resolve, reject) => {
            this.rejectOpen = reject;
            this.openTimer = setTimeout(() => this.fail(new Error('Soniox connection timed out.')), openTimeout);
            this.socket.onopen = () => {
                if (this.closed) return;
                clearTimeout(this.openTimer);
                try {
                    this.socket.send(JSON.stringify(sonioxConfiguration(settings, sampleRate)));
                    this.pending.drain(buffer => this.socket.send(buffer));
                    resolve();
                } catch { this.fail(new Error('Could not start the Soniox audio stream.')); }
            };
        });
        this.socket.onmessage = event => {
            try {
                if (typeof event.data !== 'string' || event.data.length > 2000000) throw new Error('Invalid Soniox response.');
                this.transcript.consume(JSON.parse(event.data));
                this.changed();
                if (this.transcript.finished) {
                    if (!this.stopping) this.fail(new Error('Soniox ended the recording unexpectedly. Received text is preserved.'));
                    else this.finishResolve?.();
                }
            } catch (error) {
                this.fail(error instanceof SyntaxError ? new Error('Invalid Soniox response.') : error);
            }
        };
        this.socket.onerror = () => this.fail(new Error('Soniox connection failed. Check the network and API region.'));
        this.socket.onclose = () => {
            if (!this.closed && !this.transcript.finished) this.fail(new Error('Soniox disconnected before all audio was transcribed.'));
        };
    }

    send(buffer) {
        if (this.closed || this.stopping) return;
        try {
            if (this.socket.bufferedAmount + this.pending.bytes + buffer.byteLength > this.maxBufferedBytes) {
                throw new Error('Network cannot keep up with audio. Recording stopped; received text is available for export.');
            }
            if (this.socket.readyState === 1) this.socket.send(buffer);
            else this.pending.push(buffer);
        } catch (error) { this.fail(error); }
    }

    async finish() {
        if (this.error) throw this.error;
        if (this.transcript.finished) return;
        this.stopping = true;
        await this.opened;
        if (this.error) throw this.error;
        return new Promise((resolve, reject) => {
            this.finishResolve = resolve;
            this.finishReject = reject;
            this.finishTimer = setTimeout(() => {
                this.fail(new Error('Final transcription timed out. The last words may be missing; received text is preserved.'));
            }, this.finishTimeout);
            try { this.socket.send(''); }
            catch { this.fail(new Error('Could not finalize the transcription. Received text is preserved.')); }
        }).finally(() => clearTimeout(this.finishTimer));
    }

    fail(error) {
        if (this.error || this.closed) return;
        this.error = error;
        this.rejectOpen(error);
        this.finishReject?.(error);
        this.close();
        this.failed(error);
    }

    close() {
        this.closed = true;
        clearTimeout(this.openTimer);
        clearTimeout(this.finishTimer);
        this.pending = new BufferedAudio(0);
        this.socket.onopen = null;
        this.socket.onmessage = null;
        this.socket.onerror = null;
        this.socket.onclose = null;
        this.socket.close();
    }
}
