"""QPSK file deframer GNU Radio block (protocol v2 with per-frame CRC-32)."""

import os
import sys
import numpy as np
from gnuradio import gr

_PROTO_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _PROTO_DIR not in sys.path:
    sys.path.insert(0, _PROTO_DIR)

import qpsk_file_proto as proto


class file_deframer_block(gr.sync_block):
    """GNU Radio sync_block wrapper around :class:`qpsk_file_proto.QpskFileDeframer`."""

    def __init__(
        self,
        preamble=list(proto.DEFAULT_PREAMBLE),
        payload_data_len=proto.DEFAULT_PAYLOAD_DATA_LEN,
        risks=0.1,
        repet=proto.DEFAULT_REPET,
        file_name="received_video_checked.mp4",
        debug=False,
    ):
        gr.sync_block.__init__(
            self,
            name="PlutoSky 7020 File Receiver",
            in_sig=[np.int8],
            out_sig=[np.float32],
        )
        self.debug = debug
        self._file_name = file_name
        self._deframer = proto.QpskFileDeframer(
            preamble=preamble,
            payload_data_len=payload_data_len,
            risks=risks,
            repet=repet,
            output_path=self._resolve_output_path(),
        )

    def _resolve_output_path(self):
        path = self._file_name
        if not os.path.isabs(path):
            path = os.path.join(os.path.dirname(os.path.abspath(__file__)), path)
        return os.path.abspath(path)

    @property
    def preamble(self):
        return self._deframer.preamble

    @preamble.setter
    def preamble(self, value):
        self._deframer.reconfigure(preamble=value)

    @property
    def payload_data_len(self):
        return self._deframer.payload_data_len

    @payload_data_len.setter
    def payload_data_len(self, value):
        self._deframer.reconfigure(payload_data_len=value)

    @property
    def repet(self):
        return self._deframer.repet

    @repet.setter
    def repet(self, value):
        self._deframer.reconfigure(repet=value)

    @property
    def risks(self):
        return self._deframer.risks

    @risks.setter
    def risks(self, value):
        self._deframer.reconfigure(risks=value)

    def __getattr__(self, name):
        return getattr(self._deframer, name)

    def start(self):
        output_path = self._resolve_output_path()
        self._deframer.start(
            output_path=output_path,
            status_log_path=output_path + ".status.jsonl",
        )
        return True

    def stop(self):
        self._deframer.stop()
        return True

    def get_status(self):
        return self._deframer.get_status()

    def work(self, input_items, output_items):
        progress = self._deframer.feed_bits(input_items[0])
        output_items[0][:] = progress
        return len(output_items[0])


# Deprecated alias kept for backwards compatibility with older flowgraphs/scripts.
blk_cal_error = file_deframer_block
