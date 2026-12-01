#!/usr/bin/env python3
import argparse
import os
import signal
import sys

from gnuradio import blocks, gr, iio


class TxIQ(gr.top_block):
    def __init__(self, args):
        gr.top_block.__init__(self, 'PlutoSky IQ waveform TX')
        self.src = blocks.file_source(gr.sizeof_gr_complex, args.input, args.repeat)
        self.sink = iio.fmcomms2_sink_fc32(args.tx_uri, [True, True], args.buffer_size, False)
        self.sink.set_len_tag_key('')
        self.sink.set_bandwidth(args.bandwidth)
        self.sink.set_frequency(int(args.freq))
        self.sink.set_samplerate(args.sample_rate)
        self.sink.set_attenuation(0, args.tx_attenuation)
        self.sink.set_filter_params('Auto', '', 0, 0)
        self.connect(self.src, self.sink)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('input')
    ap.add_argument('--tx-uri', default=os.environ.get('TX_URI', 'ip:192.168.5.201'))
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--sample-rate', type=int, default=1024000)
    ap.add_argument('--bandwidth', type=int, default=768000)
    ap.add_argument('--tx-attenuation', type=float, default=10.0)
    ap.add_argument('--buffer-size', type=int, default=262144)
    ap.add_argument('--repeat', action=argparse.BooleanOptionalAction, default=True)
    args = ap.parse_args()
    tb = TxIQ(args)
    print(f'TX_IQ input={args.input} uri={args.tx_uri} freq={args.freq/1e9:.4f}GHz fs={args.sample_rate} bw={args.bandwidth}', flush=True)
    tb.start()

    def sig_handler(sig=None, frame=None):
        tb.stop()
        tb.wait()
        sys.exit(0)

    signal.signal(signal.SIGINT, sig_handler)
    signal.signal(signal.SIGTERM, sig_handler)
    tb.wait()


if __name__ == '__main__':
    main()
