# Lab report

Copy this file for each lab. One report per lab. Keep the section order. Put the plot or table in **Result**. Quote one row from the capture sheet in **Collected data**.

Title, your name, lab file name, date.

## Aim

One paragraph. State what this lab measures on this board.

## Setup

Board, FPGA image (`fmcomms2/zed` or openwifi `zed_fmcs2`), cable or antenna, and the second board when the lab uses one. Name the software: pyadi-iio, or `sdr0` plus the openwifi app note you followed.

## Method

The waveform or the frame you sent, and the radio settings that differ from the lab file. Point at the lab file for the steps you ran unchanged.

## Collected data

Paste one row from `output/course/captures.csv`, or the same fields written by hand. Name the `.npy`, audio, or video file and its length. The binary stays in `output/course/` and is not part of the report file in git.

## Result

One plot or one table made from that capture. For an IQ lab, show IQ versus time or the constellation, and say which receiver chain it is. State the number you were asked to find (frequency offset, subcarrier spacing, power difference between the two receivers, or a decoded file that plays).

## Comparison

Fill this in when the lab names another lab. Say what was the same and what the second image or the second setup changed. Leave the heading in place and write "This lab has no pair" when it does not.

## What the hardware cannot do

State the limit this board hits in this lab. For the Wi-Fi 6 and Wi-Fi 7 labs this section is required: the waveform is 20 MHz wide, the AD9361 analog bandwidth stops at 56 MHz, and the openwifi image in this tree is Wi-Fi 4. A 20 MHz teaching waveform is not an 802.11ax or 802.11be modem.
