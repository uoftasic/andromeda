import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, ReadOnly, RisingEdge

class rob_model:
    def __init__(self):
        data = ([0] * 32 for _ in range(ROB_DEPTH))

async def reset(dut):
    dut.flush.value = 0
    dut.alloc_valid.value = 0
    dut.alloc_uop.value = 0
    dut.wb.value = 0
    dut.irq_pending.value = 0
    dut.mtvec.value = 0
    dut.mepc.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 3)


async def start(dut):
    dut.rst_n.value = 0
    Clock(dut.clk, 10, "ns").start()
    await reset(dut)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    await FallingEdge(dut.clk)
    return rob_model


@cocotb.test() # test reset
async def test_reset(dut):
    await start(dut)
    assert dut.free_cnt.value == 32, f"free_cnt after reset: expected 32, got {dut.free_cnt.value}"
    assert dut.cm_valid.value == 0, f"cm_valid after reset: expected 0, got {dut.cm_valid.value}"
    assert dut.flush_valid.value == 0, f"flush_valid after reset: expected 0, got {dut.flush_valid.value}"
    assert dut.trap_valid.value == 0, f"trap_valid after reset: expected 0, got {dut.trap_valid.value}"



    