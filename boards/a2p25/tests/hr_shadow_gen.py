# usage: hr_shadow_gen.py <git-rev> <outdir>   (called by hr_shadow.sh)
# Build lockstep benches: each existing ctrl TB gets a second, OLD controller
# (git ref given) fed the same user inputs and the same device response; every
# 2.3 ns phase step compares all outputs and the PHY pad drive.
import re,subprocess,sys
import os
T=os.path.dirname(os.path.abspath(__file__))            # boards/a2p25/tests
W=os.path.abspath(os.path.join(T,'..','..','..'))       # repo root
ref=sys.argv[1]                                          # git revision of the OLD controller
S=sys.argv[2]                                            # output directory
os.makedirs(S,exist_ok=True)
old=subprocess.check_output(['git','-C',W,'show',ref+':hdl/hyperram/hyperram_ctrl.sv']).decode()
old=re.sub(r'\bmodule hyperram_ctrl\b','module hyperram_ctrl_old',old)
open(S+'/hyperram_ctrl_old.sv','w').write(old)
# output ports + widths from the module header
hdr=old[old.index('module hyperram_ctrl_old'):]; hdr=hdr[:hdr.index(');')]
outs={}
for m in re.finditer(r'output\s+(?:wire|logic)\s*(\[[^\]]+\])?\s*(\w+)',hdr): outs[m.group(2)]=m.group(1) or ''
for tb in ['test_hyperram_ctrl','test_xccela_ctrl']:
    t=open(W+'/boards/a2p25/tests/'+tb+'.sv').read()
    a=t.index('hyperram_ctrl #('); b=t.index(');',t.index(') u_dut (',a))+2
    inst=t[a:b].replace('hyperram_ctrl #(','hyperram_ctrl_old #(').replace(') u_dut (',') u_old (')
    decl=[]; cmp=[]
    def rep(m):
        p,s=m.group(1),m.group(2).strip()
        if p in outs:
            w=outs[p].replace('ADDR_WIDTH','ADDR_WIDTH')
            decl.append('    wire %s s_%s;'%(w,p))
            if s: cmp.append((p,s))
            return '.%s (s_%s)'%(p,p)
        if p in('hr_dq','hr_rwds'): return '.%s (s_%s)'%(p,p)
        return m.group(0)
    inst=re.sub(r'\.(\w+)\s*\(([^()]*)\)',rep,inst)
    chk=' || '.join('(s_%s !== %s)'%(p,s) for p,s in cmp)
    add='''
    // ---------------- lockstep shadow (old controller) ----------------
    wire [7:0] s_hr_dq; wire s_hr_rwds;
    assign s_hr_dq = h_dq_in; assign s_hr_rwds = h_rwds_in;
%s
    %s
    integer shadow_mism = 0, shadow_checks = 0;
    wire sh_pad = (u_old.u_phy.dq_tri !== u_dut.u_phy.dq_tri) || (u_old.u_phy.rwds_tri !== u_dut.u_phy.rwds_tri) ||
                  (u_old.u_phy.dq_out !== u_dut.u_phy.dq_out) || (u_old.u_phy.rwds_out !== u_dut.u_phy.rwds_out);
    wire sh_usr = %s;
    always @(u_h.ph) begin
        #0.4;
        shadow_checks = shadow_checks + 1;
        if (sh_pad || sh_usr) begin
            shadow_mism = shadow_mism + 1;
            if (shadow_mism <= 8) begin
                $display("[%%0t] SHADOW MISMATCH pad=%%b usr=%%b", $time, sh_pad, sh_usr);
%s
            end
        end
    end
    final $display("SHADOW checks=%%0d mismatches=%%0d", shadow_checks, shadow_mism);
    // forced condition the models never produce (bench data checks then fail;
    // only the lockstep counts): RWDS latency sample held low -> 2x fallback
    initial begin
        if ($test$plusargs("SH_LATSMP0")) begin force u_dut.lat_smp = 1'b0; force u_old.lat_smp = 1'b0; end
    end
'''%('\n'.join(decl),inst,chk,'\n'.join('                if (s_%s !== %s) $display("    %s old=%%h new=%%h", s_%s, %s);'%(p,s,p,p,s) for p,s in cmp))
    k=t.rindex('endmodule')
    open(S+'/'+tb+'_sh.sv','w').write(t[:k]+add+t[k:])
print('ok',len(outs),'outputs')
