#!/usr/bin/env python3
import argparse
import os
import signal
import sys

from gnuradio import blocks, gr, iio


class RxCapture(gr.top_block):
    def __init__(self, args):
        gr.top_block.__init__(self, 'PlutoSky IQ capture RX')
        self.src = iio.fmcomms2_source_fc32(args.rx_uri, [True, True], args.buffer_size)
        self.src.set_len_tag_key('')
        self.src.set_frequency(int(args.freq))
        self.src.set_samplerate(args.sample_rate)
        self.src.set_gain_mode(0, 'manual')
        self.src.set_gain(0, args.rx_gain)
        self.src.set_quadrature(True)
        self.src.set_rfdc(True)
        self.src.set_bbdc(True)
        self.src.set_filter_params('Auto', '', 0, 0)
        self.head = blocks.head(gr.sizeof_gr_complex, args.num_samples)
        self.sink = blocks.file_sink(gr.sizeof_gr_complex, args.output, False)
        self.connect(self.src, self.head, self.sink)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('output')
    ap.add_argument('--num-samples', type=int, required=True)
    ap.add_argument('--rx-uri', default=os.environ.get('RX_URI', 'ip:192.168.5.200'))
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--sample-rate', type=int, default=1024000)
    ap.add_argument('--bandwidth', type=int, default=768000)
    ap.add_argument('--rx-gain', type=float, default=35.0)
    ap.add_argument('--buffer-size', type=int, default=32768)
    args = ap.parse_args()
    tb = RxCapture(args)
    print(f'RX_IQ output={args.output} n={args.num_samples} uri={args.rx_uri} freq={args.freq/1e9:.4f}GHz fs={args.sample_rate} bw={args.bandwidth}', flush=True)
    tb.start()
    tb.wait()
    print('RX_IQ_DONE', flush=True)


if __name__ == '__main__':
    main()
