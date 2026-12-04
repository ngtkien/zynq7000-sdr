function [rx_out_i, rx_out_q, tx_out_i, tx_out_q, stats] = dfe_rf_model(rx_i, rx_q, tx_i, tx_q, cfg)
%DFE_RF_MODEL  Bit-accurate fixed-point Octave/MATLAB reference for user_slot_dfe_rf v2.0.
% Models all v2.0 datapath blocks in pure integer arithmetic matching RTL:
%   - RX: 26-bit accumulator shift-IIR DC blocker (dfe_dc_blocker.v) +
%         2x2 Q2.14 IQ imbalance compensator (dfe_iq_comp.v) + 256-sample EWMA power
%   - TX: Rectangular clipper OR 3-segment shift-add + 256-entry recip ROM Polar CFR +
%         Q1.14 smooth burst envelope gate ramp (dfe_tx_cfr_ramp.v) + EWMA power
%
% Inputs:
%   rx_i, rx_q : 12-bit signed integers [-2048..2047] (row vectors)
%   tx_i, tx_q : 16-bit signed integers [-32768..32767] (row vectors)
%   cfg        : optional struct overriding reset defaults (CTRL = 0x00000083)

if nargin < 5 || isempty(cfg), cfg = struct(); end
cfg = apply_defaults(cfg);

% ---------- RX pipeline: DC blocker -> 2x2 IQ comp -> RX power meter ----------
nrx = numel(rx_i);
rx_i = sat12_vec(round(double(rx_i(:).')));
rx_q = sat12_vec(round(double(rx_q(:).')));

rx_dc_active = (~cfg.rx_bypass) && cfg.rx_dc_en;
rx_iq_active = (~cfg.rx_bypass) && cfg.rx_iq_en;
k_shift = min(14, max(4, round(cfg.rx_dc_shift)));
dc_stride = round(cfg.rx_dc_valid_stride);

if rx_dc_active
  [dc_i, est_i] = dc_block_12(rx_i, k_shift, dc_stride);
  [dc_q, est_q] = dc_block_12(rx_q, k_shift, dc_stride);
else
  dc_i = rx_i;
  dc_q = rx_q;
  est_i = zeros(1, nrx);
  est_q = zeros(1, nrx);
end

if rx_iq_active
  gi = round(cfg.rx_iq_gain_i);
  gq = round(cfg.rx_iq_gain_q);
  pc = round(cfg.rx_iq_phase_c);
  sum_i = dc_i * gi + 8192;
  sum_q = dc_i * pc + dc_q * gq + 8192;
  rx_out_i = sat12_vec(floor(sum_i / 16384));
  rx_out_q = sat12_vec(floor(sum_q / 16384));
else
  rx_out_i = dc_i;
  rx_out_q = dc_q;
end

rx_pwr_avg = ewma_power_256(rx_out_i, rx_out_q);

% Monitor clipped raw RX input against 12-bit threshold
rx_clip_th = min(2047, max(0, round(cfg.rx_clip_thresh)));
rx_clip_cnt = sum((abs(rx_i) > rx_clip_th) | (abs(rx_q) > rx_clip_th));

% ---------- TX pipeline: Polar/Rect CFR + Burst Envelope Ramp -> TX power ----------
tx_i = sat16_vec(round(double(tx_i(:).')));
tx_q = sat16_vec(round(double(tx_q(:).')));
ntx = numel(tx_i);

% 256-entry reciprocal ROM: round(2^29 / (32768 + k*128 + 64))
recip_rom = zeros(1, 256);
for k = 0:255
  denom = 32768 + k*128 + 64;
  recip_rom(k+1) = floor((536870912 + floor(denom / 2)) / denom);
end

clip_th = min(32767, max(0, round(cfg.tx_clip_thresh)));
step_c  = min(16384, max(1, round(cfg.tx_ramp_step)));
env_q14 = 16384;

tx_out_i = zeros(1, ntx);
tx_out_q = zeros(1, ntx);
tx_clip_cnt = 0;

for n = 1:ntx
  if ~cfg.tx_gate_en
    env_q14 = 16384;
  elseif cfg.tx_burst_mute
    env_q14 = max(0, env_q14 - step_c);
  else
    env_q14 = min(16384, env_q14 + step_c);
  end

  xi = tx_i(n);
  xq = tx_q(n);
  if cfg.tx_bypass
    tx_out_i(n) = xi;
    tx_out_q(n) = xq;
    continue;
  end

  % 3-segment shift-add vector magnitude estimate
  ai = abs(xi);
  aq = abs(xq);
  mx = max(ai, aq);
  mn = min(ai, aq);
  l1 = mx + floor(mn / 8) - floor(mx / 128);
  l2 = mx - floor(mx / 16) + floor(mn / 4) + floor(mn / 8);
  l3 = mx - (floor(mx / 8) + floor(mx / 16)) + floor(mn / 2) + floor(mn / 8);
  mag = min(65535, max([mx, l1, l2, l3]));

  rect_i = min(clip_th, max(-clip_th, xi));
  rect_q = min(clip_th, max(-clip_th, xq));
  rect_hit = (rect_i ~= xi) || (rect_q ~= xq);
  exceeds = (mag > clip_th) && (mag ~= 0);

  if cfg.tx_clip_en && ~cfg.tx_cfr_mode
    eff_i = rect_i;
    eff_q = rect_q;
  else
    eff_i = xi;
    eff_q = xq;
  end

  % CLZ + normalized ROM lookup
  if mag == 0
    clz = 15;
  else
    clz = 15 - floor(log2(mag));
  end
  norm_m = mod(mag * (2^clz), 65536);
  rom_addr = mod(floor(norm_m / 128), 256);
  rom_val = recip_rom(rom_addr + 1);
  cfr_prod = clip_th * rom_val;
  cfr_shifted = floor(cfr_prod / (2^(15 - clz)));
  if cfg.tx_clip_en && cfg.tx_cfr_mode && exceeds
    cfr_gain = min(16384, cfr_shifted);
  else
    cfr_gain = 16384;
  end

  if cfg.tx_gate_en
    env_i = sat16_vec(floor((eff_i * env_q14 + 8192) / 16384));
    env_q = sat16_vec(floor((eff_q * env_q14 + 8192) / 16384));
  else
    env_i = eff_i;
    env_q = eff_q;
  end

  if ~cfg.tx_cfr_mode && ~cfg.tx_gate_en
    tx_out_i(n) = env_i;
    tx_out_q(n) = env_q;
  else
    tx_out_i(n) = sat16_vec(floor((env_i * cfr_gain + 8192) / 16384));
    tx_out_q(n) = sat16_vec(floor((env_q * cfr_gain + 8192) / 16384));
  end

  if cfg.tx_clip_en
    if cfg.tx_cfr_mode
      tx_clip_cnt = tx_clip_cnt + double(exceeds);
    else
      tx_clip_cnt = tx_clip_cnt + double(rect_hit);
    end
  end
end

tx_pwr_avg = ewma_power_256(floor(tx_out_i / 16), floor(tx_out_q / 16));

stats = struct( ...
  'rx_dc_est_i', est_i(end), ...
  'rx_dc_est_q', est_q(end), ...
  'rx_peak_i', max([0, abs(rx_i)]), ...
  'rx_peak_q', max([0, abs(rx_q)]), ...
  'tx_peak_i', max([0, abs(tx_i)]), ...
  'tx_peak_q', max([0, abs(tx_q)]), ...
  'rx_clip_cnt', rx_clip_cnt, ...
  'tx_clip_cnt', tx_clip_cnt, ...
  'rx_pwr_avg', rx_pwr_avg, ...
  'tx_pwr_avg', tx_pwr_avg, ...
  'env_final', env_q14 ...
);
end

function cfg = apply_defaults(c)
defs = struct( ...
  'rx_bypass', 1, 'tx_bypass', 1, 'rx_dc_en', 0, 'tx_clip_en', 0, ...
  'rx_dc_shift', 8, 'rx_dc_valid_stride', 12, 'rx_iq_en', 0, 'tx_cfr_mode', 0, 'tx_gate_en', 0, ...
  'tx_burst_mute', 0, 'tx_clip_thresh', 32752, 'rx_clip_thresh', 2016, ...
  'rx_iq_gain_i', 16384, 'rx_iq_gain_q', 16384, 'rx_iq_phase_c', 0, ...
  'tx_ramp_step', 256 ...
);
fn = fieldnames(defs);
for k = 1:numel(fn)
  if ~isfield(c, fn{k})
    c.(fn{k}) = defs.(fn{k});
  end
end
cfg = c;
end

function [y, dc_hist] = dc_block_12(x, shift_k, valid_stride)
%DC_BLOCK_12  Bit-exact 12-bit DC blocker matching dfe_dc_blocker.v.
% Models 26-bit signed accumulator wrap, 12-bit signed truncation of dc_est
% (acc_reg >>> shift_k)[11:0], and the 4-stage RTL feedback pipeline
% (zero extra sample delay at AD9361 valid_stride >= 4, e.g. 20 MSPS @ 240 MHz;
% cycle-accurate 3-sample feedback delay when valid_stride == 1).
if nargin < 3 || isempty(valid_stride), valid_stride = 12; end
stride = max(1, round(valid_stride));
n = numel(x);
y = zeros(1, n);
dc_hist = zeros(1, n);
pow2k = 2^shift_k;
mod26 = 2^26;

% Cycle-accurate state matching dfe_dc_blocker.v stages 1a, 1b, 2, 3
diff_raw_d1 = 0; sub_vld_d1 = false;
diff_d2 = 0;     acc_upd_d2 = false;
acc_reg = 0;     acc_upd_d3 = false;
dc_est = 0;
out_idx = 0;

total_steps = n * stride + 1;
for step = 0:(total_steps - 1)
  valid_in = (step < n * stride) && (mod(step, stride) == 0);
  if valid_in
    in_sample = x(floor(step / stride) + 1);
  else
    in_sample = 0;
  end

  % Combinational diff_w & diff_sat
  diff_w = in_sample - dc_est;
  diff_sat = min(2047, max(-2048, diff_raw_d1));

  % Next-cycle registers (non-blocking NBA order)
  next_diff_raw_d1 = diff_raw_d1;
  next_sub_vld_d1 = valid_in;
  if valid_in
    next_diff_raw_d1 = diff_w;
  end

  next_diff_d2 = diff_d2;
  next_acc_upd_d2 = sub_vld_d1;
  if sub_vld_d1
    out_idx = out_idx + 1;
    y(out_idx) = diff_sat;
    next_diff_d2 = diff_sat;
  end

  next_acc_reg = acc_reg;
  next_acc_upd_d3 = acc_upd_d2;
  if acc_upd_d2
    next_acc_reg = acc_reg + diff_d2;
    if next_acc_reg >= mod26/2, next_acc_reg = next_acc_reg - mod26; end
    if next_acc_reg < -mod26/2, next_acc_reg = next_acc_reg + mod26; end
  end

  next_dc_est = dc_est;
  if acc_upd_d3
    % 12-bit signed truncation of (acc_reg >>> shift_k) matching dc_est[11:0]
    dc_raw = floor(acc_reg / pow2k);
    next_dc_est = mod(dc_raw + 2048, 4096) - 2048;
  end

  diff_raw_d1 = next_diff_raw_d1;
  sub_vld_d1 = next_sub_vld_d1;
  diff_d2 = next_diff_d2;
  acc_upd_d2 = next_acc_upd_d2;
  acc_reg = next_acc_reg;
  acc_upd_d3 = next_acc_upd_d3;
  dc_est = next_dc_est;
  if valid_in
    dc_hist(floor(step / stride) + 1) = dc_est;
  end
end
if n > 0
  dc_hist(n) = dc_est;
end
end

function pwr = ewma_power_256(xi, xq)
acc = 0;
pwr = 0;
for k = 1:numel(xi)
  inst = xi(k)^2 + xq(k)^2;
  pwr = floor(acc / 256);
  acc = acc + inst - pwr;
end
end

function y = sat12_vec(x)
y = min(2047, max(-2048, x));
end

function y = sat16_vec(x)
y = min(32767, max(-32768, x));
end
