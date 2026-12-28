// Reorder buffer (Spec 10, Section 3.1). A 32-entry circular buffer that
// allocates in program order at dispatch, completes out of order from the
// writeback buses, and retires up to 4 instructions per cycle from its head.
// Decides every trap and flush.
module rob
  import andromeda_pkg::*;
(
  input  logic                              clk,
  input  logic                              rst_n,

  input  logic                              flush,          // be_flush (the ROB empties itself after raising it)

  // Allocation from dispatch
  input  logic [DISPATCH_W-1:0]             alloc_valid,
  input  uop_t [DISPATCH_W-1:0]             alloc_uop,
  output rob_id_t [DISPATCH_W-1:0]          alloc_id,       // Tail + 0..3
  output logic [$clog2(ROB_DEPTH+1)-1:0]    free_cnt,       // Free entries
  output rob_id_t                           head_id,        // Oldest entry, for serializing uops and age checks

  input  wb_t [NUM_PORTS-1:0]               wb,             // Completion, exceptions, branch outcomes, fflags

  // Retirement to rename (rrat, free lists)
  output logic [COMMIT_W-1:0]               cm_valid,
  output logic [COMMIT_W-1:0]               cm_rd_en,
  output logic [COMMIT_W-1:0]               cm_rd_fp,
  output logic [COMMIT_W-1:0][AREG_W-1:0]   cm_rd_arch,
  output ptag_t [COMMIT_W-1:0]              cm_prd,
  output ptag_t [COMMIT_W-1:0]              cm_old_prd,

  // Retirement to lsu
  output logic [$clog2(COMMIT_W+1)-1:0]     cm_load_cnt,    // Retired loads
  output logic [$clog2(COMMIT_W+1)-1:0]     cm_store_cnt,   // Retired stores

  // To csr_unit
  output logic [FFLAGS_W-1:0]               fflags_accrue,  // OR of fflags of retired FP instructions
  output logic [$clog2(COMMIT_W+1)-1:0]     instret_inc,    // Instructions retired this cycle
  output logic                              trap_valid,     // Exception or interrupt being taken
  output logic [EXC_CAUSE_W-1:0]            trap_cause,
  output logic [XLEN-1:0]                   trap_pc,
  output logic [XLEN-1:0]                   trap_tval,
  output logic                              trap_is_irq,
  output logic                              mret_valid,     // MRET retired

  // From csr_unit
  input  logic                              irq_pending,    // Enabled interrupt pending
  input  logic [XLEN-1:0]                   mtvec,          // Trap restart address
  input  logic [XLEN-1:0]                   mepc,           // MRET restart address

  // To pipe_ctrl
  output logic                              flush_valid,
  output logic [XLEN-1:0]                   flush_pc,

  // Commit trace, one lane per retiring instruction; lane 0 is in the low bits.
  // Fields follow andromeda_top (file 01 lists them but isn't in the repo).
  output logic [COMMIT_W-1:0]               trace_valid,    // One bit per retiring instruction this cycle
  output logic [COMMIT_W-1:0][XLEN-1:0]     trace_pc,       // PC of each retiring instruction
  output logic [COMMIT_W-1:0][ILEN-1:0]     trace_instr,    // Encoding of each retiring instruction
  output logic [COMMIT_W-1:0]               trace_rd_we,    // Architectural register write of each
  output logic [COMMIT_W-1:0]               trace_rd_fp,    //   retiring instruction: write enable,
  output logic [COMMIT_W-1:0][AREG_W-1:0]   trace_rd_addr,  //   FP file, register number
  output logic [COMMIT_W-1:0][XLEN-1:0]     trace_rd_data,  //   and value written
  output logic                              trace_trap      // An exception or interrupt was taken this cycle
);

  // --types and states--

  // store the instruction information given at dispatch which is needed later for retiring
  typedef struct packed {
    logic [XLEN-1:0]   pc;
    fu_type_e          fu_type;  // with op, identifies loads, stores and MRET
    logic [OP_W-1:0]   op;
    logic              rd_en;
    logic              rd_fp;
    logic [AREG_W-1:0] rd_arch;
    ptag_t             prd;
    ptag_t             old_prd;
  } rob_entry_t;

  // known at writeback, read at retire
  typedef struct packed {
    logic [XLEN-1:0]     data;
    logic                exc_valid;
    exc_cause_e          exc_cause;
    logic [XLEN-1:0]     exc_tval;
    logic [FFLAGS_W-1:0] fflags;
    logic                br_taken;
    logic [XLEN-1:0]     br_target;
    logic                br_mispredict;
  } rob_result_t;

  // circular buffer
  logic [ROB_DEPTH-1:0] stored_instructions_q; // stores which instructions in the ROB buffer are valid
  logic [ROB_DEPTH-1:0] completed_instructions_q; // which of the valid instructions are completed

  rob_entry_t entries_q [ROB_DEPTH]; // stores entries at allocate
  rob_result_t results_q [ROB_DEPTH]; // stores results at writeback

  rob_id_t head_q, tail_q; // stores the head and tail postion

  // --allocate--

  // keep track of wrap around
  logic [ROB_IDX_W-1:0] alloc_idx [DISPATCH_W]; // {5 bits by 32 lines}
  logic [$clog2(DISPATCH_W+1)-1:0] alloc_cnt;

  always_comb begin

    alloc_cnt = 'b0;

    // allocate entries from dispatch
    for (int i = 0; i < DISPATCH_W; i++) begin
      alloc_id[i] = tail_q + ROB_ID_W'(i); // which ROB slots to populate
      alloc_idx[i] = ROB_IDX_W'(tail_q + ROB_ID_W'(i)); // casts to lower 5 bits
      alloc_cnt += alloc_valid[i]; // how many instructions are being allocated
    end

    // update head_id and free_cnt
    head_id = head_q;
    free_cnt = ROB_ID_W'(ROB_DEPTH) - (tail_q - head_q);
  end

  always_ff @(posedge clk, negedge rst_n) begin

    if (!rst_n) begin
      entries_q <= '{default: '0};
      tail_q <= '0;

    end else if (flush_valid || flush) begin
      entries_q <= '{default: '0};
      tail_q <= '0;

    end else begin
      // find new dispatch instructions and move tail
      for (int i = 0; i < DISPATCH_W; i++) begin 
        if (alloc_valid[i]) begin

          // save each instructions information into entries_q at dispatch
          entries_q[alloc_idx[i]] <= '{
            pc: alloc_uop[i].pc,
            fu_type: alloc_uop[i].fu_type,
            op: alloc_uop[i].op,
            rd_en: alloc_uop[i].rd_en,
            rd_fp: alloc_uop[i].rd_fp,
            rd_arch: alloc_uop[i].rd_arch,
            prd: alloc_uop[i].prd,
            old_prd: alloc_uop[i].old_prd
          };

        end
      end

      tail_q <= tail_q + ROB_ID_W'(alloc_cnt);
    end
  end

  // --writeback--

  always_ff @(posedge clk, negedge rst_n) begin
    if (!rst_n) begin
      results_q <= '{default: '0};

    end else if (flush_valid || flush) begin
    results_q <= '{default: '0};

    end else begin

      // exceptions know already at allocate / dispatch
      for (int i = 0; i < DISPATCH_W; i++) begin
        if (alloc_valid[i] && alloc_uop[i].exc_valid) begin
          results_q[alloc_idx[i]] <= '{
            exc_valid: 1'b1,
            exc_cause: alloc_uop[i].exc_cause,
            exc_tval: (alloc_uop[i].exc_cause == EXC_INSTR_ACCESS_FAULT) ? alloc_uop[i].pc : '0,
            default: '0
          };
        end
      end

      // mark finished instructions from the execution units, in any order
      for (int i = 0; i < NUM_PORTS; i++) begin
        if (wb[i].valid) begin // wb[i] is the output of the ith execution unit 
          // save the result of the execution for commit
          results_q[wb[i].rob_id[ROB_IDX_W-1:0]] <= '{
            data: wb[i].data,
            exc_valid: wb[i].exc_valid,
            exc_cause: wb[i].exc_cause,
            exc_tval: wb[i].exc_tval,
            fflags: wb[i].fflags,
            br_taken: wb[i].br_taken,
            br_target: wb[i].br_target,
            br_mispredict: wb[i].br_mispredict
          };
        end
      end
    end    

  end

  // --retire--

  // keep track of wrap around
  logic [ROB_IDX_W-1:0] retire_idx [COMMIT_W]; // {5 bits by 32 lines}
  logic [$clog2(COMMIT_W+1)-1:0] retire_cnt;

  logic ok_order; // goes low at the first entry that can't retire
  logic take_irq, take_exc, take_mispred, take_mret; // flush signals
  logic [ROB_IDX_W-1:0] flush_idx; // instruction index to recover from flush

  always_comb begin

    // signals to determine if a flush is needed
    take_mispred = 1'b0;

    take_mret = 1'b0;

    take_exc = 1'b0;

    take_irq = irq_pending && stored_instructions_q[head_q[ROB_IDX_W-1:0]] && entries_q[head_q[ROB_IDX_W-1:0]].fu_type != FU_CSR; // take interrupt if irq_pending from csr and valid instructions at head

    ok_order = !(take_irq || take_exc); // if execption or interrupt dont retire anything

    retire_cnt = '0;

    flush_idx = head_q[ROB_IDX_W-1:0]; // default value

    // check up to 4 entries from head, stopping at the first unfinished one or 
    for (int i = 0; i < COMMIT_W; i++) begin
      retire_idx[i] = ROB_IDX_W'(head_q + ROB_ID_W'(i)); // casts to lower 5 bits

      ok_order = ok_order && stored_instructions_q[retire_idx[i]] && completed_instructions_q[retire_idx[i]];

      if (ok_order) begin

        take_exc = results_q[retire_idx[i]].exc_valid; // check if exception
        
        ok_order = !take_exc;

        flush_idx = retire_idx[i]; // instruction index to recover from flush

      end

      retire_cnt += ok_order; // how many instructions are being committed

      if (ok_order) begin // make sure valid instructions before checking mispredict and mret

        take_mispred = results_q[retire_idx[i]].br_mispredict; // check mispredict

        take_mret = entries_q[retire_idx[i]].fu_type == FU_CSR && entries_q[retire_idx[i]].op == OP_W'(CSR_MRET); // check mret

        flush_idx = retire_idx[i]; // instruction index to recover from flush

      end

      if (take_mret || take_mispred) ok_order = '0;

    end

    cm_load_cnt = '0;
    cm_store_cnt = '0;
    fflags_accrue = '0;

    for (int i = 0; i < COMMIT_W; i++) begin
      // send corresponding signals to units for retiring
      rob_entry_t e;
      rob_result_t r;
      logic v;
      e = entries_q[retire_idx[i]];
      r = results_q[retire_idx[i]];
      v = (i < retire_cnt);

      // to rename
      cm_valid[i] = v;
      cm_rd_en[i] = v && e.rd_en;
      cm_rd_fp[i] = e.rd_fp;
      cm_rd_arch[i] = e.rd_arch;
      cm_prd[i] = e.prd;
      cm_old_prd[i] = e.old_prd;

      // to lsu
      if (v && e.fu_type == FU_LSU && e.op == OP_W'(LSU_LOAD))  cm_load_cnt  += 1;
      if (v && e.fu_type == FU_LSU && e.op == OP_W'(LSU_STORE)) cm_store_cnt += 1;

      // to csr
      if (v && e.fu_type == FU_FPU) fflags_accrue |= r.fflags;

      // to trace
      trace_valid[i]   = v;
      trace_pc[i]      = e.pc;
      trace_instr[i]   = '0;  
      trace_rd_we[i]   = v && e.rd_en;
      trace_rd_fp[i]   = e.rd_fp;
      trace_rd_addr[i] = e.rd_arch;
      trace_rd_data[i] = r.data;
    end

    // trap: if exception or interrupt, give control to mtvec handler
    trap_valid  = take_exc || take_irq;
    trap_is_irq = take_irq;      
    trap_cause  = take_irq ? EXC_CAUSE_W'(/* irq cause from csr? */ 0)
                          : EXC_CAUSE_W'(results_q[flush_idx].exc_cause);
    trap_pc     = entries_q[flush_idx].pc;   // becomes mepc
    trap_tval   = take_irq ? '0 : results_q[flush_idx].exc_tval;
    trace_trap  = trap_valid;
    mret_valid = take_mret;

    // flush
    flush_valid = trap_valid || take_mispred || take_mret;

    if (trap_valid) flush_pc = mtvec; // go to handler
    else if (take_mret) flush_pc = mepc; // return from handler
    else if (results_q[flush_idx].br_taken) flush_pc = results_q[flush_idx].br_target; // resets to branch target
    else flush_pc = entries_q[flush_idx].pc + 4; // branch not taken go to next instruction

    instret_inc = retire_cnt; // tell csr how many instructions retired
  end
    
  always_ff @(posedge clk, negedge rst_n) begin
    if (!rst_n) begin
      head_q <= '0;

    end else if (flush_valid || flush) begin
      head_q <= '0;

    end else begin
      head_q <= head_q + ROB_ID_W'(retire_cnt);

    end
  end

  // --status--

  always_ff @(posedge clk, negedge rst_n) begin
    if (!rst_n) begin
      completed_instructions_q <= '0;
      stored_instructions_q <= '0;

    end else if (flush_valid || flush) begin
      completed_instructions_q <= '0;
      stored_instructions_q <= '0;

    end else begin

      // allocate
      for (int i = 0; i < DISPATCH_W; i++) begin
        if (alloc_valid[i]) begin
          stored_instructions_q[alloc_idx[i]] <= 1;
          completed_instructions_q[alloc_idx[i]] <= alloc_uop[i].exc_valid; // invalid instructions start as complete
        end
      end

      // writeback
      for (int i = 0; i < NUM_PORTS; i++) begin
        if (wb[i].valid) completed_instructions_q[wb[i].rob_id[ROB_IDX_W-1:0]] <= 1; // set the completed instruction to 1
      end

      // retire
      for (int i = 0; i < COMMIT_W; i++) begin
        if (i < retire_cnt) stored_instructions_q[retire_idx[i]] <= '0;
      end

    end
  end

endmodule