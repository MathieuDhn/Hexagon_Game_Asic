# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge

H_TOTAL = 800
V_TOTAL = 525
BTN_RELEASED = 0b0000_0011  # ui_in[1:0] are active-low buttons


async def reset(dut):
    clock = Clock(dut.clk, 40, unit="ns")  # 25 MHz pixel clock
    cocotb.start_soon(clock.start())
    dut.ena.value = 1
    dut.ui_in.value = BTN_RELEASED
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)


@cocotb.test()
async def test_reset_state(dut):
    await reset(dut)
    assert dut.uio_oe.value == 0xFF, "uio must be driven as outputs (score)"
    assert dut.uio_out.value == 0, "score must be 0 after reset"


@cocotb.test()
async def test_hsync_timing(dut):
    await reset(dut)
    await FallingEdge(dut.hsync)
    t0 = round(cocotb.utils.get_sim_time("ns"))
    await RisingEdge(dut.hsync)
    t1 = round(cocotb.utils.get_sim_time("ns"))
    await FallingEdge(dut.hsync)
    t2 = round(cocotb.utils.get_sim_time("ns"))
    assert (t1 - t0) == 96 * 40, f"hsync pulse width {(t1 - t0) / 40} px"
    assert (t2 - t0) == H_TOTAL * 40, f"line period {(t2 - t0) / 40} px"


@cocotb.test()
async def test_vsync_and_start(dut):
    await reset(dut)
    await FallingEdge(dut.vsync)
    t0 = round(cocotb.utils.get_sim_time("ns"))
    await RisingEdge(dut.vsync)
    t1 = round(cocotb.utils.get_sim_time("ns"))
    assert (t1 - t0) == 2 * H_TOTAL * 40, f"vsync width {(t1 - t0) / 40 / H_TOTAL} lines"

    # Press "counterclockwise" for a couple of frames: the game must start
    # (restart_armed gets set on the first frame with buttons released).
    dut.ui_in.value = BTN_RELEASED & ~0b01
    await FallingEdge(dut.vsync)
    await FallingEdge(dut.vsync)
    dut.ui_in.value = BTN_RELEASED
    await FallingEdge(dut.vsync)
    t2 = round(cocotb.utils.get_sim_time("ns"))
    assert (t2 - t0) == 3 * H_TOTAL * V_TOTAL * 40, "frame period wrong"
    assert dut.uio_out.value == 0, "no point can be scored in the first frames"
