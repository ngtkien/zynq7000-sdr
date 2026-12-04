#!/usr/bin/env python
# coding=utf-8
"""
Embedded Python Blocks:

Each time this file is saved, GRC will instantiate the first class it finds
to get ports and parameters of your block. The arguments to __init__  will
be the parameters. All of them are required to have default values!
"""

import os
import sys
import numpy as np
from gnuradio import gr
import pmt

_PROTO_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _PROTO_DIR not in sys.path:
    sys.path.insert(0, _PROTO_DIR)

import qpsk_file_proto as proto


class epb_blk(gr.sync_block):
    """QPSK file transfer TX framing block (protocol v2 with per-frame CRC-32)."""

    def __init__(
        self,
        file_path="",
        payload_data_len=proto.DEFAULT_PAYLOAD_DATA_LEN,
        preamble=list(proto.DEFAULT_PREAMBLE),
        n_zero_frame=proto.DEFAULT_N_ZERO_FRAME,
        repet=proto.DEFAULT_REPET,
    ):
        gr.sync_block.__init__(
            self,
            name="MyFileSink",
            in_sig=None,
            out_sig=[np.uint8],
        )

        self.in_port_name = "test/transfer"
        self.message_port_register_in(pmt.intern(self.in_port_name))
        self.set_msg_handler(pmt.intern(self.in_port_name), self.handle_msg)

        self._file_path = file_path
        self._build_preamble = list(preamble)
        self._build_payload_len = int(payload_data_len)
        self._build_n_zero_frame = int(n_zero_frame)
        self._build_repet = int(repet)

        self._framer = proto.QpskFileFramer(
            preamble=self._build_preamble,
            payload_data_len=self._build_payload_len,
            n_zero_frame=self._build_n_zero_frame,
            repet=self._build_repet,
        )

        debug_frame = self._framer.build_debug_frame()
        self.test_data = np.frombuffer(debug_frame, dtype=np.uint8)
        self.test_data_len = len(self.test_data)
        self._test_data_2x = np.concatenate((self.test_data, self.test_data))

        self.file_data = np.empty(0, dtype=np.uint8)
        self.file_data_len = 0
        self.current_position = 0
        self.test_current_position = 0
        # test: 1=debug frames, 0=file transfer, 2=idle (zeros after send)
        self.test = 1
        self.transfer_done = False
        self.transfer_started = False

    def start(self):
        file_path = self._file_path
        if not os.path.isabs(file_path):
            file_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), file_path)

        self._framer = proto.QpskFileFramer(
            preamble=self._build_preamble,
            payload_data_len=self._build_payload_len,
            n_zero_frame=self._build_n_zero_frame,
            repet=self._build_repet,
        )
        wire_bytes = self._framer.build_frames_from_file(file_path)
        self.file_data = np.frombuffer(wire_bytes, dtype=np.uint8)
        self.file_data_len = len(self.file_data)
        self.current_position = 0
        frame_bytes = proto.frame_byte_len(
            len(self._build_preamble), self._build_payload_len, self._build_repet
        )
        print(
            "total wire len:%d bytes, pre_file_frame_num:%d, frame_bytes:%d"
            % (self.file_data_len, self._build_n_zero_frame, frame_bytes),
            flush=True,
        )
        return True

    def handle_msg(self, msg):
        x = pmt.to_python(msg)[1]
        if x == 1:
            self.current_position = 0
            self.test = 0
            self.transfer_done = False
            self.transfer_started = True
        else:
            # Manual toggle back to debug training frames
            self.test = 1

    def _mark_transfer_done(self):
        if self.transfer_started and not self.transfer_done:
            self.transfer_done = True
            # Idle (zeros) after the file -- do NOT resume debug frames.
            # Debug flood was being decoded as a new file header on RX and
            # blocked CRC completion (stuck ~99% / missing last frames).
            self.test = 2
            print("[QPSK TX] file send done (idling RF)", flush=True)

    def work(self, input_items, output_items):
        o_len = len(output_items[0])
        if self.test == 2:
            output_items[0][:] = 0
        elif self.test == 1:
            for idx in range(0, o_len, self.test_data_len):
                take = min(o_len - idx, self.test_data_len)
                pos = self.test_current_position
                output_items[0][idx : idx + take] = self._test_data_2x[pos : pos + take]
                self.test_current_position = (pos + take) % self.test_data_len
        else:
            left = self.file_data_len - self.current_position
            if left >= o_len:
                output_items[0][0:o_len] = self.file_data[
                    self.current_position : self.current_position + o_len
                ]
                self.current_position += o_len
            elif left > 0:
                output_items[0][0:left] = self.file_data[
                    self.current_position : self.current_position + left
                ]
                output_items[0][left:] = 0
                self.current_position += left
                self._mark_transfer_done()
            else:
                self._mark_transfer_done()
                output_items[0][:] = 0

        return len(output_items[0])
