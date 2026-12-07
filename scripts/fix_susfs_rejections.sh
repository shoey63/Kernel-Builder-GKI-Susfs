#!/usr/bin/env bash
# scripts/fix_susfs_rejections.sh
set -euo pipefail

echo ">>> Starting SUSFS patch fixup routine..."
cd kernel_workspace

# 2. Kernel 6.6+: Fix mm/rmap.c Redundant SuSFS Backport
if [ -f "common/mm/rmap.c.rej" ]; then
    echo ">>> Found rmap.c.rej. Analyzing kernel version compatibility..."
    if grep -q "tlb_gather_mmu_vma" "common/mm/rmap.c"; then
        echo "  -> Native mmu_gather logic detected in source (6.6+ behavior)."
        echo "  -> The SuSFS backport is redundant. Safely ignoring the rejection!"
        rm "common/mm/rmap.c.rej"
    else
        echo "  [-] CRITICAL: Kernel lacks native TLB backport and genuinely needs the patch." >&2
    fi
fi

# 3. Kernel 6.6+: Fix fs/proc/task_mmu.c show_smaps_rollup rejection
if [ -f "common/fs/proc/task_mmu.c.rej" ]; then
    echo ">>> Found task_mmu.c.rej. Analyzing failure type..."
    if grep -q "show_smaps_rollup" "common/fs/proc/task_mmu.c.rej"; then
        echo "  -> show_smaps_rollup rejection detected. Injecting bypass logic surgically..."
        
        # Use an awk state machine to inject EXACTLY once, only inside show_smaps_rollup
        awk '
        BEGIN { state = 0 }
        
        # State 0: Hunt for the target function
        state == 0 && /static int show_smaps_rollup/ { state = 1 }
        
        # State 1: Inside function, hunt for the specific "if" block
        state == 1 && /if \(vma->vm_start < last_vma_end\) \{/ {
            print "#ifdef CONFIG_KSU_SUSFS_SUS_MAP"
            print "\t\tif (vma->vm_file && SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file)))"
            print "\t\t\tgoto bypass_orig_flow;"
            print "#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP"
            state = 2
        }
        
        # State 2: Hunt for the VERY NEXT variable assignment to inject the label
        state == 2 && /last_vma_end = vma->vm_end;/ {
            print "#ifdef CONFIG_KSU_SUSFS_SUS_MAP"
            print "bypass_orig_flow:"
            print "#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP"
            state = 3 # Shut down injection logic permanently
        }
        
        { print $0 }
        ' common/fs/proc/task_mmu.c > common/fs/proc/task_mmu.tmp && mv common/fs/proc/task_mmu.tmp common/fs/proc/task_mmu.c

        # Sanity validation
        if grep -q 'bypass_orig_flow:' common/fs/proc/task_mmu.c; then
            echo "  -> task_mmu.c bypass logic fix verified!"
            rm "common/fs/proc/task_mmu.c.rej"
        else
            echo "  [-] WARNING: task_mmu.c bypass fix failed!" >&2
        fi
    fi
fi

# 4. Kernel 5.10/5.15: Fix fs/stat.c vfs_statx rejection
if [ -f "common/fs/stat.c.rej" ]; then
    echo ">>> Found stat.c.rej. Analyzing failure type..."
    if grep -q "vfs_statx" "common/fs/stat.c.rej" && grep -q "ksu_handle_stat" "common/fs/stat.c.rej"; then
        echo "  -> vfs_statx rejection detected. Injecting SuSFS stat/kstat hooks surgically..."

        if awk '
        BEGIN { in_func = 0; did_lookup = 0; did_kstat = 0 }

        /^(static )?int vfs_statx\(/ { in_func = 1 }

        in_func && !did_lookup && /error = user_path_at\(dfd, filename, lookup_flags, &path\);/ {
            print "#ifdef CONFIG_KSU_SUSFS"
            print "\tfname = getname_flags(filename, lookup_flags, NULL);"
            print ""
            print "\tif (likely(susfs_is_current_proc_no_su()))"
            print "\t\tgoto orig_flow;"
            print ""
            print "\tif (static_branch_likely(&ksu_su_compat_enabled)) {"
            print "\t\tif (unlikely(__ksu_is_allow_uid_for_current(current_uid().val)))"
            print "\t\t\tksu_handle_stat(&dfd, &fname, &flags);"
            print "\t}"
            print ""
            print "orig_flow:"
            print "\terror = filename_lookup(dfd, fname, lookup_flags, &path, NULL);"
            print "\t// no putname(fname) here as filename_lookup() has it done for us already;"
            print "#else"
            print $0
            print "#endif // #ifdef CONFIG_KSU_SUSFS"
            did_lookup = 1
            next
        }

        in_func && !did_kstat && /stat->mnt_id = real_mount\(path\.mnt\)->mnt_id;/ {
            print "#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT"
            print "\tif (stat->result_mask & (STATX_SUS_KSTAT_FUSE | STATX_SUS_KSTAT)) {"
            print "\t\tstat->result_mask &= ~(STATX_SUS_KSTAT_FUSE | STATX_SUS_KSTAT);"
            print "\t\tgoto bypass_orig_flow;"
            print "\t}"
            print "#endif // #ifdef CONFIG_KSU_SUSFS_SUS_KSTAT"
            print $0
            print "#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT"
            print "bypass_orig_flow:"
            print "#endif // #ifdef CONFIG_KSU_SUSFS_SUS_KSTAT"
            did_kstat = 1
            next
        }

        in_func && /^\}/ { in_func = 0 }

        { print $0 }

        END {
            if (!(did_lookup && did_kstat)) exit 1
        }
        ' common/fs/stat.c > common/fs/stat.c.tmp; then
            mv common/fs/stat.c.tmp common/fs/stat.c
            echo "  -> stat.c vfs_statx hook injection verified!"
            rm "common/fs/stat.c.rej"
        else
            rm -f common/fs/stat.c.tmp
            echo "  [-] WARNING: stat.c vfs_statx anchor line mismatch! Dumping vfs_statx() for inspection:" >&2
            awk '/^(static )?int vfs_statx\(/,/^\}/' common/fs/stat.c >&2 || true
        fi
    fi
fi

# 5. Kernel 6.6+: Fix scripts/kallsyms.c undeclared 'p' from susfs4ksu@8451587a
if [ -f "common/scripts/kallsyms.c" ] && grep -Fq "for (p = ksu_susfs_prefixes; *p; p++)" "common/scripts/kallsyms.c"; then
    echo ">>> Checking scripts/kallsyms.c for undeclared 'p' in is_ignored_symbol()..."
    rc=0
    awk '
    BEGIN { in_func = 0; has_p_decl = 0; state = 0; fixed = 0 }

    /^static bool is_ignored_symbol\(/ { in_func = 1; has_p_decl = 0 }

    in_func && state == 0 && /^[[:space:]]*(static[[:space:]]+)?const[[:space:]]+char[[:space:]]+\*[[:space:]]*(const[[:space:]]+)?\*[[:space:]]*p[[:space:]]*[;=]/ {
        has_p_decl = 1
    }

    in_func && !has_p_decl && state == 0 && /for \(p = ksu_susfs_prefixes; \*p; p\+\+\)/ {
        print "\t{"
        print "\t\tconst char * const *ksu_p;"
        print "\t\tfor (ksu_p = ksu_susfs_prefixes; *ksu_p; ksu_p++)"
        state = 1
        next
    }

    state == 1 && /strncmp\(name, \*p, strlen\(\*p\)\)/ {
        gsub(/\*p/, "*ksu_p")
        print
        state = 2
        next
    }

    state == 2 && /return true;/ {
        print
        print "\t}"
        state = 0
        fixed = 1
        next
    }

    in_func && /^\}/ { in_func = 0 }

    { print }

    END {
        if (state != 0) exit 2
        if (fixed) exit 0
        exit 10
    }
    ' common/scripts/kallsyms.c > common/scripts/kallsyms.c.tmp || rc=$?

    if [ "$rc" -eq 0 ]; then
        mv common/scripts/kallsyms.c.tmp common/scripts/kallsyms.c
        echo "  -> Fixed undeclared 'p' in scripts/kallsyms.c (scoped ksu_p loop)."
    elif [ "$rc" -eq 10 ]; then
        rm -f common/scripts/kallsyms.c.tmp
        echo "  -> [i] SKIPPED: 'p' is already declared before the loop in is_ignored_symbol()."
    else
        rm -f common/scripts/kallsyms.c.tmp
        echo "  [-] CRITICAL: Unexpected scripts/kallsyms.c loop structure; fixup aborted." >&2
        exit 1
    fi
fi

# Final Validation
echo ">>> Checking for unresolved patch rejections..."
mapfile -t REMAINING_REJ < <(find common -type f -name '*.rej')

if [ ${#REMAINING_REJ[@]} -gt 0 ]; then
  echo "[-] CRITICAL: Unresolved patch rejections found!" >&2
  for f in "${REMAINING_REJ[@]}"; do
    echo "  - $f" >&2
    echo "=== $f Contents ===" >&2
    cat "$f" >&2
  done
  exit 1
else
  echo ">>> All patch rejections resolved successfully!"
fi
