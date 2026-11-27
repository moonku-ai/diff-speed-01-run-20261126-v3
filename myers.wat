;; diff-speed v3 — exact makefun-diff 1.0.0 in WASM, written from scratch from the
;; vendor spec (RULES.txt + makefun-diff header). Scalar Myers first; SIMD later.
;; Layout: one bump allocator ($hp). solveOne takes a heap mark, does all scratch
;; work, writes the patch, copies it down to the mark and resets $hp past it.
;; The patch buffer returned stays valid until the next solveOne call.
(module
  (memory (export "mem") 16)
  (global $hp (mut i32) (i32.const 4096))
  ;; row base pointers for backtrack (set by $myers)
  (global $vRows (mut i32) (i32.const 0))
  ;; hash table (set by $internInit)
  (global $htBase (mut i32) (i32.const 0))
  (global $htMask (mut i32) (i32.const 0))
  (global $idPtrBase (mut i32) (i32.const 0))
  (global $idLenBase (mut i32) (i32.const 0))
  (global $nextId (mut i32) (i32.const 0))

  ;; ---- allocator ---------------------------------------------------------
  (func $ensure (param $need i32)
    (local $have i32) (local $grow i32)
    (local.set $have (i32.mul (memory.size) (i32.const 65536)))
    (if (i32.gt_u (local.get $need) (local.get $have))
      (then
        (local.set $grow
          (i32.div_u
            (i32.add (i32.sub (local.get $need) (local.get $have)) (i32.const 65535))
            (i32.const 65536)))
        (if (i32.eqz (memory.grow (local.get $grow))) (then (unreachable))))))

  (func $alloc (export "alloc") (param $n i32) (result i32)
    (local $p i32)
    (local.set $p (global.get $hp))
    (call $ensure (i32.add (local.get $p) (i32.add (local.get $n) (i32.const 1024))))
    (global.set $hp
      (i32.and (i32.add (i32.add (local.get $p) (local.get $n)) (i32.const 7))
               (i32.const -8)))
    (local.get $p))

  ;; ---- byte helpers ------------------------------------------------------
  ;; memcmp over (a,alen) vs (b,blen): 0 when equal (lengths must already match)
  (func $bytesEq (param $a i32) (param $b i32) (param $len i32) (result i32)
    (local $i i32)
    (local.set $i (i32.const 0))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $len)))
        (if (i32.ne (i32.load8_u (i32.add (local.get $a) (local.get $i)))
                    (i32.load8_u (i32.add (local.get $b) (local.get $i))))
          (then (return (i32.const 0))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)))
    (i32.const 1))

  ;; ---- line hashing + interning ------------------------------------------
  ;; FNV-1a over 4-byte words + tail bytes, finalised. Lines are short.
  (func $hashLine (param $ptr i32) (param $len i32) (result i32)
    (local $h i32) (local $i i32) (local $end i32) (local $w i32)
    (local.set $h (i32.const 2166136261))
    (local.set $i (i32.const 0))
    (local.set $end (i32.and (local.get $len) (i32.const -4)))
    (block $wdone
      (loop $w
        (br_if $wdone (i32.ge_u (local.get $i) (local.get $end)))
        (local.set $w (i32.load align=1 (i32.add (local.get $ptr) (local.get $i))))
        (local.set $h (i32.mul (i32.xor (local.get $h) (local.get $w)) (i32.const 16777619)))
        (local.set $i (i32.add (local.get $i) (i32.const 4)))
        (br $w)))
    (block $tdone
      (loop $t
        (br_if $tdone (i32.ge_u (local.get $i) (local.get $len)))
        (local.set $h (i32.mul
          (i32.xor (local.get $h) (i32.load8_u (i32.add (local.get $ptr) (local.get $i))))
          (i32.const 16777619)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $t)))
    (local.set $h (i32.xor (local.get $h) (i32.shr_u (local.get $h) (i32.const 16))))
    (local.get $h))

  (func $internInit (param $capLog2 i32) (param $maxIds i32)
    (local $cap i32) (local $i i32)
    (local.set $cap (i32.shl (i32.const 1) (local.get $capLog2)))
    (global.set $htMask (i32.sub (local.get $cap) (i32.const 1)))
    (global.set $htBase (call $alloc (i32.mul (local.get $cap) (i32.const 8))))
    ;; slots: (hash, id); id = -1 means empty. Fill with 0xFF.
    (memory.fill (global.get $htBase) (i32.const 255) (i32.mul (local.get $cap) (i32.const 8)))
    (global.set $idPtrBase (call $alloc (i32.mul (local.get $maxIds) (i32.const 4))))
    (global.set $idLenBase (call $alloc (i32.mul (local.get $maxIds) (i32.const 4))))
    (global.set $nextId (i32.const 0)))

  ;; intern one line (bytes at ptr/len); returns its id.
  (func $intern (param $ptr i32) (param $len i32) (result i32)
    (local $h i32) (local $slot i32) (local $sh i32) (local $sid i32)
    (local $id i32) (local $sp i32) (local $sl i32)
    (local.set $h (call $hashLine (local.get $ptr) (local.get $len)))
    (local.set $slot (i32.and (local.get $h) (global.get $htMask)))
    (block $found (result i32)
      (loop $probe
        (local.set $sh (i32.load (i32.add (global.get $htBase)
                                          (i32.mul (local.get $slot) (i32.const 8)))))
        (local.set $sid (i32.load (i32.add (global.get $htBase)
                                           (i32.add (i32.mul (local.get $slot) (i32.const 8))
                                                    (i32.const 4)))))
        (if (i32.eq (local.get $sid) (i32.const -1))
          (then
            (local.set $id (global.get $nextId))
            (global.set $nextId (i32.add (local.get $id) (i32.const 1)))
            (i32.store (i32.add (global.get $htBase) (i32.mul (local.get $slot) (i32.const 8)))
                       (local.get $h))
            (i32.store (i32.add (global.get $htBase)
                                (i32.add (i32.mul (local.get $slot) (i32.const 8)) (i32.const 4)))
                       (local.get $id))
            (i32.store (i32.add (global.get $idPtrBase) (i32.mul (local.get $id) (i32.const 4)))
                       (local.get $ptr))
            (i32.store (i32.add (global.get $idLenBase) (i32.mul (local.get $id) (i32.const 4)))
                       (local.get $len))
            (br $found (local.get $id))))
        (if (i32.eq (local.get $sh) (local.get $h))
          (then
            (local.set $sp (i32.load (i32.add (global.get $idPtrBase)
                                              (i32.mul (local.get $sid) (i32.const 4)))))
            (local.set $sl (i32.load (i32.add (global.get $idLenBase)
                                              (i32.mul (local.get $sid) (i32.const 4)))))
            (if (i32.and (i32.eq (local.get $sl) (local.get $len))
                         (call $bytesEq (local.get $sp) (local.get $ptr) (local.get $len)))
              (then (br $found (local.get $sid))))))
        (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1))
                                  (global.get $htMask)))
        (br $probe))
      (unreachable)))

  ;; ---- line splitting -----------------------------------------------------
  ;; Split text (ptr,len) into lines at 0x0A; write start offsets (n+1 entries,
  ;; offs[n] = len) at offPtr; returns n.
  (func $splitLines (param $ptr i32) (param $len i32) (param $offPtr i32) (result i32)
    (local $i i32) (local $j i32)
    (i32.store (local.get $offPtr) (i32.const 0))
    (local.set $i (i32.const 0))
    (local.set $j (i32.const 1))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $len)))
        (if (i32.eq (i32.load8_u (i32.add (local.get $ptr) (local.get $i))) (i32.const 10))
          (then
            (i32.store (i32.add (local.get $offPtr) (i32.mul (local.get $j) (i32.const 4)))
                       (i32.add (local.get $i) (i32.const 1)))
            (local.set $j (i32.add (local.get $j) (i32.const 1)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)))
    (if (i32.eqz (local.get $len))
      (then (return (i32.const 0))))
    (if (i32.eq (i32.load8_u (i32.add (local.get $ptr)
                                      (i32.sub (local.get $len) (i32.const 1))))
                (i32.const 10))
      (then
        ;; last line ends with \n: n = j-1, offs[n] already = len
        (return (i32.sub (local.get $j) (i32.const 1)))))
    ;; last line has no \n: n = j, offs[n] = len
    (i32.store (i32.add (local.get $offPtr) (i32.mul (local.get $j) (i32.const 4)))
               (local.get $len))
    (local.get $j))

  ;; ---- Myers forward pass (scalar) ---------------------------------------
  ;; X[d][j] (j=0..d, k=2j-d) = old lines consumed after the snake; -1 unreached.
  ;; Returns (D, jD). Row base pointers are stored in $vRows (i32 array, D+1 entries).
  (func $myers (param $oldIds i32) (param $N i32) (param $newIds i32) (param $M i32)
        (result i32 i32)
    (local $rowPtrs i32) (local $d i32) (local $j i32) (local $k i32)
    (local $prev i32) (local $cur i32) (local $pv i32)
    (local $del i32) (local $ins i32) (local $x0 i32)
    (local.set $rowPtrs (call $alloc (i32.mul (i32.add (i32.add (local.get $N) (local.get $M)) (i32.const 1)) (i32.const 4))))
    (global.set $vRows (local.get $rowPtrs))
    ;; row 0: snake from (0,0)
    (local.set $cur (call $alloc (i32.const 16)))
    (i32.store (local.get $rowPtrs) (local.get $cur))
    (local.set $x0 (i32.const 0))
    (block $s0done
      (loop $s0
        (br_if $s0done (i32.ge_u (local.get $x0) (local.get $N)))
        (br_if $s0done (i32.ge_u (local.get $x0) (local.get $M)))
        (br_if $s0done (i32.ne (i32.load (i32.add (local.get $oldIds) (i32.mul (local.get $x0) (i32.const 4))))
                                (i32.load (i32.add (local.get $newIds) (i32.mul (local.get $x0) (i32.const 4))))))
        (local.set $x0 (i32.add (local.get $x0) (i32.const 1)))
        (br $s0)))
    (i32.store (local.get $cur) (local.get $x0))
    (if (i32.and (i32.ge_u (local.get $x0) (local.get $N)) (i32.ge_u (local.get $x0) (local.get $M)))
      (then (return (i32.const 0) (i32.const 0))))
    (local.set $d (i32.const 1))
    (block $dout
      (loop $dloop
        (br_if $dout (i32.gt_u (local.get $d) (i32.add (local.get $N) (local.get $M))))
        (local.set $prev (i32.load (i32.add (local.get $rowPtrs)
                                            (i32.mul (i32.sub (local.get $d) (i32.const 1)) (i32.const 4)))))
        (local.set $cur (call $alloc (i32.and (i32.add (i32.mul (i32.add (local.get $d) (i32.const 1)) (i32.const 4)) (i32.const 15)) (i32.const -16))))
        (i32.store (i32.add (local.get $rowPtrs) (i32.mul (local.get $d) (i32.const 4))) (local.get $cur))
        (local.set $j (i32.const 0))
        (block $jout
          (loop $jloop
            (br_if $jout (i32.gt_u (local.get $j) (local.get $d)))
            (local.set $k (i32.sub (i32.mul (local.get $j) (i32.const 2)) (local.get $d)))
            (local.set $del (i32.const -1))
            (local.set $ins (i32.const -1))
            (if (i32.gt_u (local.get $j) (i32.const 0))
              (then
                (local.set $pv (i32.load (i32.add (local.get $prev)
                                                   (i32.mul (i32.sub (local.get $j) (i32.const 1)) (i32.const 4)))))
                (if (i32.and (i32.ge_s (local.get $pv) (i32.const 0)) (i32.lt_u (local.get $pv) (local.get $N)))
                  (then (local.set $del (i32.add (local.get $pv) (i32.const 1)))))))
            (if (i32.lt_u (local.get $j) (local.get $d))
              (then
                (local.set $pv (i32.load (i32.add (local.get $prev) (i32.mul (local.get $j) (i32.const 4)))))
                (if (i32.and (i32.ge_s (local.get $pv) (i32.const 0))
                             (i32.le_u (i32.sub (local.get $pv) (local.get $k)) (local.get $M)))
                  (then (local.set $ins (local.get $pv))))))
            (if (i32.and (i32.lt_s (local.get $del) (i32.const 0)) (i32.lt_s (local.get $ins) (i32.const 0)))
              (then
                (i32.store (i32.add (local.get $cur) (i32.mul (local.get $j) (i32.const 4))) (i32.const -1)))
              (else
                (local.set $x0 (if (result i32) (i32.ge_s (local.get $del) (local.get $ins))
                                   (then (local.get $del)) (else (local.get $ins))))
                ;; snake
                (block $sdone
                  (loop $s
                    (br_if $sdone (i32.ge_u (local.get $x0) (local.get $N)))
                    (br_if $sdone (i32.ge_u (i32.sub (local.get $x0) (local.get $k)) (local.get $M)))
                    (br_if $sdone (i32.ne (i32.load (i32.add (local.get $oldIds) (i32.mul (local.get $x0) (i32.const 4))))
                                            (i32.load (i32.add (local.get $newIds) (i32.mul (i32.sub (local.get $x0) (local.get $k)) (i32.const 4))))))
                    (local.set $x0 (i32.add (local.get $x0) (i32.const 1)))
                    (br $s)))
                (i32.store (i32.add (local.get $cur) (i32.mul (local.get $j) (i32.const 4))) (local.get $x0))
                (if (i32.and (i32.ge_u (local.get $x0) (local.get $N))
                             (i32.ge_u (i32.sub (local.get $x0) (local.get $k)) (local.get $M)))
                  (then (return (local.get $d) (local.get $j))))))
            (local.set $j (i32.add (local.get $j) (i32.const 1)))
            (br $jloop)))
        (local.set $d (i32.add (local.get $d) (i32.const 1)))
        (br $dloop)))
    (unreachable))

  ;; ---- backtrack ----------------------------------------------------------
  ;; Rebuild the edit runs [{kind,count}] over the trimmed middle.
  ;; Returns (runsPtr, runsLen); kind is '=' (61), '-' (45) or '+' (43).
  (func $backtrack (param $oldIds i32) (param $N i32) (param $newIds i32) (param $M i32)
                   (param $D i32) (param $jD i32) (result i32 i32)
    (local $rowPtrs i32) (local $rev i32) (local $revLen i32)
    (local $runs i32) (local $runsLen i32)
    (local $d i32) (local $j i32) (local $k i32) (local $x i32)
    (local $prev i32) (local $pv i32) (local $del i32) (local $ins i32)
    (local $xBase i32) (local $prevJ i32) (local $edit i32) (local $snake i32)
    (local $i i32) (local $kind i32) (local $count i32) (local $last i32)
    (local.set $rowPtrs (global.get $vRows))
    (local.set $rev (call $alloc (i32.mul (i32.add (i32.mul (local.get $D) (i32.const 2)) (i32.const 3)) (i32.const 8))))
    (local.set $revLen (i32.const 0))
    (local.set $d (local.get $D))
    (local.set $j (local.get $jD))
    (local.set $x (i32.load (i32.add (i32.load (i32.add (local.get $rowPtrs) (i32.mul (local.get $d) (i32.const 4))))
                                      (i32.mul (local.get $j) (i32.const 4)))))
    (block $bout
      (loop $bloop
        (br_if $bout (i32.eqz (local.get $d)))
        (local.set $k (i32.sub (i32.mul (local.get $j) (i32.const 2)) (local.get $d)))
        (local.set $prev (i32.load (i32.add (local.get $rowPtrs)
                                            (i32.mul (i32.sub (local.get $d) (i32.const 1)) (i32.const 4)))))
        (local.set $del (i32.const -1))
        (local.set $ins (i32.const -1))
        (if (i32.gt_u (local.get $j) (i32.const 0))
          (then
            (local.set $pv (i32.load (i32.add (local.get $prev)
                                              (i32.mul (i32.sub (local.get $j) (i32.const 1)) (i32.const 4)))))
            (if (i32.and (i32.ge_s (local.get $pv) (i32.const 0)) (i32.lt_u (local.get $pv) (local.get $N)))
              (then (local.set $del (i32.add (local.get $pv) (i32.const 1)))))))
        (if (i32.lt_u (local.get $j) (local.get $d))
          (then
            (local.set $pv (i32.load (i32.add (local.get $prev) (i32.mul (local.get $j) (i32.const 4)))))
            (if (i32.and (i32.ge_s (local.get $pv) (i32.const 0))
                         (i32.le_u (i32.sub (local.get $pv) (local.get $k)) (local.get $M)))
              (then (local.set $ins (local.get $pv))))))
        (if (i32.and (i32.lt_s (local.get $del) (i32.const 0)) (i32.lt_s (local.get $ins) (i32.const 0)))
          (then (unreachable)))
        (if (i32.ge_s (local.get $del) (local.get $ins))
          (then (local.set $xBase (local.get $del)) (local.set $prevJ (i32.sub (local.get $j) (i32.const 1))) (local.set $edit (i32.const 45)))
          (else (local.set $xBase (local.get $ins)) (local.set $prevJ (local.get $j)) (local.set $edit (i32.const 43))))
        (local.set $snake (i32.sub (local.get $x) (local.get $xBase)))
        (if (i32.gt_s (local.get $snake) (i32.const 0))
          (then
            (i32.store (i32.add (local.get $rev) (i32.mul (local.get $revLen) (i32.const 8))) (i32.const 61))
            (i32.store (i32.add (local.get $rev) (i32.add (i32.mul (local.get $revLen) (i32.const 8)) (i32.const 4))) (local.get $snake))
            (local.set $revLen (i32.add (local.get $revLen) (i32.const 1)))))
        (i32.store (i32.add (local.get $rev) (i32.mul (local.get $revLen) (i32.const 8))) (local.get $edit))
        (i32.store (i32.add (local.get $rev) (i32.add (i32.mul (local.get $revLen) (i32.const 8)) (i32.const 4))) (i32.const 1))
        (local.set $revLen (i32.add (local.get $revLen) (i32.const 1)))
        (local.set $d (i32.sub (local.get $d) (i32.const 1)))
        (local.set $j (local.get $prevJ))
        (local.set $x (i32.load (i32.add (i32.load (i32.add (local.get $rowPtrs) (i32.mul (local.get $d) (i32.const 4))))
                                          (i32.mul (local.get $j) (i32.const 4)))))
        (br $bloop)))
    (if (i32.gt_s (local.get $x) (i32.const 0))
      (then
        (i32.store (i32.add (local.get $rev) (i32.mul (local.get $revLen) (i32.const 8))) (i32.const 61))
        (i32.store (i32.add (local.get $rev) (i32.add (i32.mul (local.get $revLen) (i32.const 8)) (i32.const 4))) (local.get $x))
        (local.set $revLen (i32.add (local.get $revLen) (i32.const 1)))))
    ;; reverse + merge same-kind into $runs
    (local.set $runs (call $alloc (i32.mul (i32.add (local.get $revLen) (i32.const 1)) (i32.const 8))))
    (local.set $runsLen (i32.const 0))
    (local.set $i (local.get $revLen))
    (block $rout
      (loop $rloop
        (br_if $rout (i32.eqz (local.get $i)))
        (local.set $i (i32.sub (local.get $i) (i32.const 1)))
        (local.set $kind (i32.load (i32.add (local.get $rev) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $count (i32.load (i32.add (local.get $rev) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (if (i32.and (i32.gt_u (local.get $runsLen) (i32.const 0))
                     (i32.eq (i32.load (i32.add (local.get $runs)
                                                 (i32.mul (i32.sub (local.get $runsLen) (i32.const 1)) (i32.const 8))))
                             (local.get $kind)))
          (then
            (local.set $last (i32.sub (local.get $runsLen) (i32.const 1)))
            (i32.store (i32.add (local.get $runs) (i32.add (i32.mul (local.get $last) (i32.const 8)) (i32.const 4)))
                       (i32.add (i32.load (i32.add (local.get $runs) (i32.add (i32.mul (local.get $last) (i32.const 8)) (i32.const 4))))
                                (local.get $count))))
          (else
            (i32.store (i32.add (local.get $runs) (i32.mul (local.get $runsLen) (i32.const 8))) (local.get $kind))
            (i32.store (i32.add (local.get $runs) (i32.add (i32.mul (local.get $runsLen) (i32.const 8)) (i32.const 4))) (local.get $count))
            (local.set $runsLen (i32.add (local.get $runsLen) (i32.const 1)))))
        (br $rloop)))
    (local.get $runs)
    (local.get $runsLen))

  ;; ---- decimal output ------------------------------------------------------
  ;; Write u32 decimal at out; returns new cursor.
  (func $writeU32 (param $out i32) (param $v i32) (result i32)
    (local $start i32) (local $end i32) (local $a i32) (local $b i32) (local $t i32)
    (local.set $start (local.get $out))
    (if (i32.eqz (local.get $v))
      (then (i32.store8 (local.get $out) (i32.const 48)) (return (i32.add (local.get $out) (i32.const 1)))))
    (block $wdone
      (loop $w
        (br_if $wdone (i32.eqz (local.get $v)))
        (i32.store8 (local.get $out) (i32.add (i32.rem_u (local.get $v) (i32.const 10)) (i32.const 48)))
        (local.set $out (i32.add (local.get $out) (i32.const 1)))
        (local.set $v (i32.div_u (local.get $v) (i32.const 10)))
        (br $w)))
    (local.set $end (i32.sub (local.get $out) (i32.const 1)))
    (local.set $a (local.get $start))
    (block $rdone
      (loop $r
        (br_if $rdone (i32.ge_u (local.get $a) (local.get $end)))
        (local.set $t (i32.load8_u (local.get $a)))
        (i32.store8 (local.get $a) (i32.load8_u (local.get $end)))
        (i32.store8 (local.get $end) (local.get $t))
        (local.set $a (i32.add (local.get $a) (i32.const 1)))
        (local.set $end (i32.sub (local.get $end) (i32.const 1)))
        (br $r)))
    (local.get $out))

  ;; Write one patch line: op byte + line bytes + ("\n%\n" when the line has no \n).
  ;; Returns new cursor.
  (func $writeLine (param $out i32) (param $op i32) (param $text i32) (param $off i32) (param $len i32) (result i32)
    (local $start i32)
    (local.set $start (i32.add (local.get $text) (local.get $off)))
    (i32.store8 (local.get $out) (local.get $op))
    (local.set $out (i32.add (local.get $out) (i32.const 1)))
    (memory.copy (local.get $out) (local.get $start) (local.get $len))
    (local.set $out (i32.add (local.get $out) (local.get $len)))
    (if (i32.or (i32.eqz (local.get $len))
                (i32.ne (i32.load8_u (i32.add (local.get $start) (i32.sub (local.get $len) (i32.const 1)))) (i32.const 10)))
      (then
        (i32.store8 (local.get $out) (i32.const 10))
        (i32.store8 (i32.add (local.get $out) (i32.const 1)) (i32.const 37))
        (i32.store8 (i32.add (local.get $out) (i32.const 2)) (i32.const 10))
        (local.set $out (i32.add (local.get $out) (i32.const 3)))))
    (local.get $out))

  ;; ---- patch formatting (mirrors the vendor's diffPatch) -------------------
  ;; runs: (kind,count) pairs. aOff/bOff: line-start tables (n+1 / m+1 entries).
  ;; Writes the patch at outPtr (capacity outCap); returns its length.
  (func $format (param $aOff i32) (param $n i32) (param $bOff i32) (param $m i32)
                (param $aText i32) (param $bText i32)
                (param $runs i32) (param $runsLen i32)
                (param $outPtr i32) (param $outCap i32) (result i32)
    (local $out i32) (local $changes i32) (local $nChanges i32)
    (local $hunks i32) (local $nHunks i32)
    (local $o i32) (local $p i32) (local $deleted i32) (local $inserted i32)
    (local $i i32) (local $kind i32) (local $count i32) (local $c i32)
    (local $h i32) (local $hi i32) (local $ci i32)
    (local $first i32) (local $last i32)
    (local $oldStart i32) (local $newStart i32) (local $after i32)
    (local $oldEnd i32) (local $newEnd i32) (local $at i32)
    (local $lineOff i32) (local $lineLen i32) (local $t i32) (local $hunkLast i32)
    (local.set $out (local.get $outPtr))
    (local.set $changes (call $alloc (i32.mul (i32.add (local.get $runsLen) (i32.const 1)) (i32.const 16))))
    (local.set $nChanges (i32.const 0))
    (local.set $o (i32.const 0)) (local.set $p (i32.const 0))
    (local.set $deleted (i32.const 0)) (local.set $inserted (i32.const 0))
    ;; build change runs
    (local.set $i (i32.const 0))
    (block $cout
      (loop $cloop
        (br_if $cout (i32.ge_u (local.get $i) (local.get $runsLen)))
        (local.set $kind (i32.load (i32.add (local.get $runs) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $count (i32.load (i32.add (local.get $runs) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (if (i32.eq (local.get $kind) (i32.const 61))
          (then
            (local.set $o (i32.add (local.get $o) (local.get $count)))
            (local.set $p (i32.add (local.get $p) (local.get $count))))
          (else
            (local.set $c (i32.const -1))
            (if (i32.gt_u (local.get $nChanges) (i32.const 0))
              (then
                (local.set $t (i32.sub (local.get $nChanges) (i32.const 1)))
                (local.set $t (i32.add (local.get $changes) (i32.mul (local.get $t) (i32.const 16))))
                (if (i32.and
                      (i32.eq (i32.add (i32.load (local.get $t))
                                       (i32.load (i32.add (local.get $t) (i32.const 8))))
                              (local.get $o))
                      (i32.eq (i32.add (i32.load (i32.add (local.get $t) (i32.const 4)))
                                       (i32.load (i32.add (local.get $t) (i32.const 12))))
                              (local.get $p)))
                  (then (local.set $c (i32.sub (local.get $nChanges) (i32.const 1)))))))
            (if (i32.eq (local.get $c) (i32.const -1))
              (then
                (local.set $c (local.get $nChanges))
                (local.set $t (i32.add (local.get $changes) (i32.mul (local.get $c) (i32.const 16))))
                (i32.store (local.get $t) (local.get $o))
                (i32.store (i32.add (local.get $t) (i32.const 4)) (local.get $p))
                (i32.store (i32.add (local.get $t) (i32.const 8)) (i32.const 0))
                (i32.store (i32.add (local.get $t) (i32.const 12)) (i32.const 0))
                (local.set $nChanges (i32.add (local.get $nChanges) (i32.const 1)))))
            (local.set $t (i32.add (local.get $changes) (i32.mul (local.get $c) (i32.const 16))))
            (if (i32.eq (local.get $kind) (i32.const 45))
              (then
                (i32.store (i32.add (local.get $t) (i32.const 8))
                           (i32.add (i32.load (i32.add (local.get $t) (i32.const 8))) (local.get $count)))
                (local.set $o (i32.add (local.get $o) (local.get $count)))
                (local.set $deleted (i32.add (local.get $deleted) (local.get $count))))
              (else
                (i32.store (i32.add (local.get $t) (i32.const 12))
                           (i32.add (i32.load (i32.add (local.get $t) (i32.const 12))) (local.get $count)))
                (local.set $p (i32.add (local.get $p) (local.get $count)))
                (local.set $inserted (i32.add (local.get $inserted) (local.get $count)))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $cloop)))
    ;; group changes into hunks (contiguous groups; store first-change index + count)
    (local.set $hunks (call $alloc (i32.mul (i32.add (local.get $nChanges) (i32.const 1)) (i32.const 8))))
    (local.set $nHunks (i32.const 0))
    (local.set $hunkLast (i32.const -1))
    (local.set $ci (i32.const 0))
    (block $hout
      (loop $hloop
        (br_if $hout (i32.ge_u (local.get $ci) (local.get $nChanges)))
        (local.set $t (i32.add (local.get $changes) (i32.mul (local.get $ci) (i32.const 16))))
        (if (i32.and
              (i32.ge_s (local.get $hunkLast) (i32.const 0))
              (i32.le_u
                (i32.sub (i32.load (local.get $t))
                         (i32.add
                           (i32.load (i32.add (local.get $changes) (i32.mul (local.get $hunkLast) (i32.const 16))))
                           (i32.load (i32.add (i32.add (local.get $changes) (i32.mul (local.get $hunkLast) (i32.const 16))) (i32.const 8)))))
                (i32.const 6)))
          (then
            (local.set $t (i32.add (local.get $hunks) (i32.mul (i32.sub (local.get $nHunks) (i32.const 1)) (i32.const 8))))
            (i32.store (i32.add (local.get $t) (i32.const 4))
                       (i32.add (i32.load (i32.add (local.get $t) (i32.const 4))) (i32.const 1))))
          (else
            (local.set $t (i32.add (local.get $hunks) (i32.mul (local.get $nHunks) (i32.const 8))))
            (i32.store (local.get $t) (local.get $ci))
            (i32.store (i32.add (local.get $t) (i32.const 4)) (i32.const 1))
            (local.set $nHunks (i32.add (local.get $nHunks) (i32.const 1)))))
        (local.set $hunkLast (local.get $ci))
        (local.set $ci (i32.add (local.get $ci) (i32.const 1)))
        (br $hloop)))
    ;; header: makefun-diff/1 old=N new=M hunks=H deleted=D inserted=I\n
    (local.set $out (call $writeStr (local.get $out) (i32.const 2048) (i32.const 19)))
    (local.set $out (call $writeU32 (local.get $out) (local.get $n)))
    (local.set $out (call $writeStr (local.get $out) (i32.const 2068) (i32.const 5)))
    (local.set $out (call $writeU32 (local.get $out) (local.get $m)))
    (local.set $out (call $writeStr (local.get $out) (i32.const 2074) (i32.const 7)))
    (local.set $out (call $writeU32 (local.get $out) (local.get $nHunks)))
    (local.set $out (call $writeStr (local.get $out) (i32.const 2082) (i32.const 9)))
    (local.set $out (call $writeU32 (local.get $out) (local.get $deleted)))
    (local.set $out (call $writeStr (local.get $out) (i32.const 2092) (i32.const 10)))
    (local.set $out (call $writeU32 (local.get $out) (local.get $inserted)))
    (local.set $out (call $writeStr (local.get $out) (i32.const 2103) (i32.const 1)))
    ;; hunks
    (local.set $hi (i32.const 0))
    (block $hkout
      (loop $hkloop
        (br_if $hkout (i32.ge_u (local.get $hi) (local.get $nHunks)))
        (local.set $t (i32.add (local.get $hunks) (i32.mul (local.get $hi) (i32.const 8))))
        (local.set $first (i32.load (local.get $t)))
        (local.set $last (i32.add (local.get $first)
                                  (i32.sub (i32.load (i32.add (local.get $t) (i32.const 4))) (i32.const 1))))
        (local.set $t (i32.add (local.get $changes) (i32.mul (local.get $first) (i32.const 16))))
        (local.set $oldStart (i32.sub (i32.load (local.get $t)) (i32.const 3)))
        (if (i32.lt_s (local.get $oldStart) (i32.const 0)) (then (local.set $oldStart (i32.const 0))))
        (local.set $newStart (i32.sub (i32.load (i32.add (local.get $t) (i32.const 4)))
                                      (i32.sub (i32.load (local.get $t)) (local.get $oldStart))))
        (local.set $t (i32.add (local.get $changes) (i32.mul (local.get $last) (i32.const 16))))
        (local.set $after (i32.sub (local.get $n)
                                   (i32.add (i32.load (local.get $t)) (i32.load (i32.add (local.get $t) (i32.const 8))))))
        (if (i32.gt_s (local.get $after) (i32.const 3)) (then (local.set $after (i32.const 3))))
        (local.set $oldEnd (i32.add (i32.add (i32.load (local.get $t)) (i32.load (i32.add (local.get $t) (i32.const 8)))) (local.get $after)))
        (local.set $newEnd (i32.add (i32.add (i32.load (i32.add (local.get $t) (i32.const 4))) (i32.load (i32.add (local.get $t) (i32.const 12)))) (local.get $after)))
        ;; "@ os ol ns nl\n"
        (local.set $out (call $writeStr (local.get $out) (i32.const 2104) (i32.const 2)))
        (local.set $out (call $writeU32 (local.get $out) (i32.add (local.get $oldStart) (i32.const 1))))
        (local.set $out (call $writeStr (local.get $out) (i32.const 2106) (i32.const 1)))
        (local.set $out (call $writeU32 (local.get $out) (i32.sub (local.get $oldEnd) (local.get $oldStart))))
        (local.set $out (call $writeStr (local.get $out) (i32.const 2106) (i32.const 1)))
        (local.set $out (call $writeU32 (local.get $out) (i32.add (local.get $newStart) (i32.const 1))))
        (local.set $out (call $writeStr (local.get $out) (i32.const 2106) (i32.const 1)))
        (local.set $out (call $writeU32 (local.get $out) (i32.sub (local.get $newEnd) (local.get $newStart))))
        (local.set $out (call $writeStr (local.get $out) (i32.const 2103) (i32.const 1)))
        ;; hunk body
        (local.set $at (local.get $oldStart))
        (local.set $ci (local.get $first))
        (block $cout2
          (loop $cloop2
            (br_if $cout2 (i32.gt_u (local.get $ci) (local.get $last)))
            (local.set $t (i32.add (local.get $changes) (i32.mul (local.get $ci) (i32.const 16))))
            ;; kept lines before this change
            (block $kdone
              (loop $kloop
                (br_if $kdone (i32.ge_u (local.get $at) (i32.load (local.get $t))))
                (local.set $lineOff (i32.load (i32.add (local.get $aOff) (i32.mul (local.get $at) (i32.const 4)))))
                (local.set $lineLen (i32.sub (i32.load (i32.add (local.get $aOff) (i32.mul (i32.add (local.get $at) (i32.const 1)) (i32.const 4)))) (local.get $lineOff)))
                (local.set $out (call $writeLine (local.get $out) (i32.const 61) (local.get $aText) (local.get $lineOff) (local.get $lineLen)))
                (local.set $at (i32.add (local.get $at) (i32.const 1)))
                (br $kloop)))
            ;; deletions
            (local.set $i (i32.const 0))
            (block $ddone
              (loop $dloop2
                (br_if $ddone (i32.ge_u (local.get $i) (i32.load (i32.add (local.get $t) (i32.const 8)))))
                (local.set $lineOff (i32.load (i32.add (local.get $aOff) (i32.mul (i32.add (i32.load (local.get $t)) (local.get $i)) (i32.const 4)))))
                (local.set $lineLen (i32.sub (i32.load (i32.add (local.get $aOff) (i32.mul (i32.add (i32.add (i32.load (local.get $t)) (local.get $i)) (i32.const 1)) (i32.const 4)))) (local.get $lineOff)))
                (local.set $out (call $writeLine (local.get $out) (i32.const 45) (local.get $aText) (local.get $lineOff) (local.get $lineLen)))
                (local.set $i (i32.add (local.get $i) (i32.const 1)))
                (br $dloop2)))
            ;; insertions
            (local.set $i (i32.const 0))
            (block $idone
              (loop $iloop
                (br_if $idone (i32.ge_u (local.get $i) (i32.load (i32.add (local.get $t) (i32.const 12)))))
                (local.set $lineOff (i32.load (i32.add (local.get $bOff) (i32.mul (i32.add (i32.load (i32.add (local.get $t) (i32.const 4))) (local.get $i)) (i32.const 4)))))
                (local.set $lineLen (i32.sub (i32.load (i32.add (local.get $bOff) (i32.mul (i32.add (i32.add (i32.load (i32.add (local.get $t) (i32.const 4))) (local.get $i)) (i32.const 1)) (i32.const 4)))) (local.get $lineOff)))
                (local.set $out (call $writeLine (local.get $out) (i32.const 43) (local.get $bText) (local.get $lineOff) (local.get $lineLen)))
                (local.set $i (i32.add (local.get $i) (i32.const 1)))
                (br $iloop)))
            (local.set $at (i32.add (i32.load (local.get $t)) (i32.load (i32.add (local.get $t) (i32.const 8)))))
            (local.set $ci (i32.add (local.get $ci) (i32.const 1)))
            (br $cloop2)))
        ;; trailing kept lines
        (block $tdone
          (loop $tloop
            (br_if $tdone (i32.ge_u (local.get $at) (local.get $oldEnd)))
            (local.set $lineOff (i32.load (i32.add (local.get $aOff) (i32.mul (local.get $at) (i32.const 4)))))
            (local.set $lineLen (i32.sub (i32.load (i32.add (local.get $aOff) (i32.mul (i32.add (local.get $at) (i32.const 1)) (i32.const 4)))) (local.get $lineOff)))
            (local.set $out (call $writeLine (local.get $out) (i32.const 61) (local.get $aText) (local.get $lineOff) (local.get $lineLen)))
            (local.set $at (i32.add (local.get $at) (i32.const 1)))
            (br $tloop)))
        (local.set $hi (i32.add (local.get $hi) (i32.const 1)))
        (br $hkloop)))
    (if (i32.gt_u (i32.sub (local.get $out) (local.get $outPtr)) (local.get $outCap)) (then (unreachable)))
    (i32.sub (local.get $out) (local.get $outPtr)))

  ;; copy a constant string from the data section to out; returns new cursor.
  (func $writeStr (param $out i32) (param $src i32) (param $len i32) (result i32)
    (memory.copy (local.get $out) (local.get $src) (local.get $len))
    (i32.add (local.get $out) (local.get $len)))

  ;; ---- one case ------------------------------------------------------------
  ;; solveOne(oldPtr, oldLen, newPtr, newLen) -> (outPtr, outLen): the patch.
  ;; The returned buffer stays valid until the next solveOne call.
  (func (export "solveOne") (param $oldPtr i32) (param $oldLen i32)
                            (param $newPtr i32) (param $newLen i32)
                            (result i32 i32)
    (local $mark i32)
    (local $oldOff i32) (local $newOff i32) (local $n i32) (local $m i32)
    (local $oldIds i32) (local $newIds i32)
    (local $i i32) (local $off i32) (local $len i32)
    (local $pre i32) (local $suf i32) (local $n2 i32) (local $m2 i32)
    (local $D i32) (local $jD i32)
    (local $runs i32) (local $runsLen i32)
    (local $fullRuns i32) (local $fullLen i32)
    (local $outBuf i32) (local $outCap i32) (local $outLen i32)
    (local.set $mark (global.get $hp))
    ;; split lines
    (local.set $oldOff (call $alloc (i32.mul (i32.add (local.get $oldLen) (i32.const 1)) (i32.const 4))))
    (local.set $n (call $splitLines (local.get $oldPtr) (local.get $oldLen) (local.get $oldOff)))
    (local.set $newOff (call $alloc (i32.mul (i32.add (local.get $newLen) (i32.const 1)) (i32.const 4))))
    (local.set $m (call $splitLines (local.get $newPtr) (local.get $newLen) (local.get $newOff)))
    ;; intern
    (call $internInit (i32.const 18) (i32.const 131072))
    (local.set $oldIds (call $alloc (i32.mul (i32.add (local.get $n) (i32.const 1)) (i32.const 4))))
    (local.set $i (i32.const 0))
    (block $iout
      (loop $iloop
        (br_if $iout (i32.ge_u (local.get $i) (local.get $n)))
        (local.set $off (i32.load (i32.add (local.get $oldOff) (i32.mul (local.get $i) (i32.const 4)))))
        (local.set $len (i32.sub (i32.load (i32.add (local.get $oldOff) (i32.mul (i32.add (local.get $i) (i32.const 1)) (i32.const 4)))) (local.get $off)))
        (i32.store (i32.add (local.get $oldIds) (i32.mul (local.get $i) (i32.const 4)))
                   (call $intern (i32.add (local.get $oldPtr) (local.get $off)) (local.get $len)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $iloop)))
    (local.set $newIds (call $alloc (i32.mul (i32.add (local.get $m) (i32.const 1)) (i32.const 4))))
    (local.set $i (i32.const 0))
    (block $jout
      (loop $jloop
        (br_if $jout (i32.ge_u (local.get $i) (local.get $m)))
        (local.set $off (i32.load (i32.add (local.get $newOff) (i32.mul (local.get $i) (i32.const 4)))))
        (local.set $len (i32.sub (i32.load (i32.add (local.get $newOff) (i32.mul (i32.add (local.get $i) (i32.const 1)) (i32.const 4)))) (local.get $off)))
        (i32.store (i32.add (local.get $newIds) (i32.mul (local.get $i) (i32.const 4)))
                   (call $intern (i32.add (local.get $newPtr) (local.get $off)) (local.get $len)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $jloop)))
    ;; trim common prefix / suffix on ids
    (local.set $pre (i32.const 0))
    (block $pdone
      (loop $ploop
        (br_if $pdone (i32.ge_u (local.get $pre) (local.get $n)))
        (br_if $pdone (i32.ge_u (local.get $pre) (local.get $m)))
        (br_if $pdone (i32.ne (i32.load (i32.add (local.get $oldIds) (i32.mul (local.get $pre) (i32.const 4))))
                              (i32.load (i32.add (local.get $newIds) (i32.mul (local.get $pre) (i32.const 4))))))
        (local.set $pre (i32.add (local.get $pre) (i32.const 1)))
        (br $ploop)))
    (local.set $suf (i32.const 0))
    (block $sdone
      (loop $sloop
        (br_if $sdone (i32.ge_u (local.get $suf) (i32.sub (local.get $n) (local.get $pre))))
        (br_if $sdone (i32.ge_u (local.get $suf) (i32.sub (local.get $m) (local.get $pre))))
        (br_if $sdone (i32.ne (i32.load (i32.add (local.get $oldIds) (i32.mul (i32.sub (i32.sub (local.get $n) (i32.const 1)) (local.get $suf)) (i32.const 4))))
                              (i32.load (i32.add (local.get $newIds) (i32.mul (i32.sub (i32.sub (local.get $m) (i32.const 1)) (local.get $suf)) (i32.const 4))))))
        (local.set $suf (i32.add (local.get $suf) (i32.const 1)))
        (br $sloop)))
    (local.set $n2 (i32.sub (i32.sub (local.get $n) (local.get $pre)) (local.get $suf)))
    (local.set $m2 (i32.sub (i32.sub (local.get $m) (local.get $pre)) (local.get $suf)))
    ;; Myers on the trimmed middle (SIMD128 over k)
    (call $myersSimd (i32.add (local.get $oldIds) (i32.mul (local.get $pre) (i32.const 4)))
                 (local.get $n2)
                 (i32.add (local.get $newIds) (i32.mul (local.get $pre) (i32.const 4)))
                 (local.get $m2))
    (local.set $jD)
    (local.set $D)
    (call $backtrack (i32.add (local.get $oldIds) (i32.mul (local.get $pre) (i32.const 4)))
                     (local.get $n2)
                     (i32.add (local.get $newIds) (i32.mul (local.get $pre) (i32.const 4)))
                     (local.get $m2)
                     (local.get $D) (local.get $jD))
    (local.set $runsLen)
    (local.set $runs)
    ;; full runs = [KEEP pre] + mid + [KEEP suf]
    (local.set $fullRuns (call $alloc (i32.mul (i32.add (local.get $runsLen) (i32.const 2)) (i32.const 8))))
    (local.set $fullLen (i32.const 0))
    (if (i32.gt_s (local.get $pre) (i32.const 0))
      (then
        (i32.store (i32.add (local.get $fullRuns) (i32.mul (local.get $fullLen) (i32.const 8))) (i32.const 61))
        (i32.store (i32.add (local.get $fullRuns) (i32.add (i32.mul (local.get $fullLen) (i32.const 8)) (i32.const 4))) (local.get $pre))
        (local.set $fullLen (i32.add (local.get $fullLen) (i32.const 1)))))
    (memory.copy (i32.add (local.get $fullRuns) (i32.mul (local.get $fullLen) (i32.const 8)))
                 (local.get $runs) (i32.mul (local.get $runsLen) (i32.const 8)))
    (local.set $fullLen (i32.add (local.get $fullLen) (local.get $runsLen)))
    (if (i32.gt_s (local.get $suf) (i32.const 0))
      (then
        (i32.store (i32.add (local.get $fullRuns) (i32.mul (local.get $fullLen) (i32.const 8))) (i32.const 61))
        (i32.store (i32.add (local.get $fullRuns) (i32.add (i32.mul (local.get $fullLen) (i32.const 8)) (i32.const 4))) (local.get $suf))
        (local.set $fullLen (i32.add (local.get $fullLen) (i32.const 1)))))
    ;; format
    (local.set $outCap (i32.add (i32.add (i32.add (local.get $oldLen) (local.get $newLen))
                                         (i32.mul (i32.add (local.get $n) (local.get $m)) (i32.const 48)))
                                (i32.const 1024)))
    (local.set $outBuf (call $alloc (local.get $outCap)))
    (local.set $outLen (call $format (local.get $oldOff) (local.get $n)
                                     (local.get $newOff) (local.get $m)
                                     (local.get $oldPtr) (local.get $newPtr)
                                     (local.get $fullRuns) (local.get $fullLen)
                                     (local.get $outBuf) (local.get $outCap)))
    ;; move the patch down to the mark, free the scratch
    (memory.copy (local.get $mark) (local.get $outBuf) (local.get $outLen))
    (global.set $hp (i32.and (i32.add (i32.add (local.get $mark) (local.get $outLen)) (i32.const 7)) (i32.const -8)))
    (local.get $mark)
    (local.get $outLen))

  ;; ---- constant strings (offsets used by $format) -------------------------
  (data (i32.const 2048) "makefun-diff/1 old=")
  (data (i32.const 2068) " new=")
  (data (i32.const 2074) " hunks=")
  (data (i32.const 2082) " deleted=")
  (data (i32.const 2092) " inserted=")
  (data (i32.const 2103) "\n")
  (data (i32.const 2104) "@ ")
  (data (i32.const 2106) " ")

  ;; ---- one Myers cell (scalar): computes X[d][j] from row d-1 --------------
  ;; Returns (x0, term) where x0 = -1 when unreached, term = 1 when (N,M) reached.
  (func $myersCell (param $prev i32) (param $oldIds i32) (param $N i32)
                   (param $newIds i32) (param $M i32) (param $d i32) (param $j i32) (param $k i32)
                   (result i32 i32)
    (local $pv i32) (local $del i32) (local $ins i32) (local $x0 i32)
    (local.set $del (i32.const -1))
    (local.set $ins (i32.const -1))
    (if (i32.gt_u (local.get $j) (i32.const 0))
      (then
        (local.set $pv (i32.load (i32.add (local.get $prev)
                                          (i32.mul (i32.sub (local.get $j) (i32.const 1)) (i32.const 4)))))
        (if (i32.and (i32.ge_s (local.get $pv) (i32.const 0)) (i32.lt_u (local.get $pv) (local.get $N)))
          (then (local.set $del (i32.add (local.get $pv) (i32.const 1)))))))
    (if (i32.lt_u (local.get $j) (local.get $d))
      (then
        (local.set $pv (i32.load (i32.add (local.get $prev) (i32.mul (local.get $j) (i32.const 4)))))
        (if (i32.and (i32.ge_s (local.get $pv) (i32.const 0))
                     (i32.le_u (i32.sub (local.get $pv) (local.get $k)) (local.get $M)))
          (then (local.set $ins (local.get $pv))))))
    (if (i32.and (i32.lt_s (local.get $del) (i32.const 0)) (i32.lt_s (local.get $ins) (i32.const 0)))
      (then (return (i32.const -1) (i32.const 0))))
    (local.set $x0 (if (result i32) (i32.ge_s (local.get $del) (local.get $ins))
                       (then (local.get $del)) (else (local.get $ins))))
    (block $sdone
      (loop $s
        (br_if $sdone (i32.ge_u (local.get $x0) (local.get $N)))
        (br_if $sdone (i32.ge_u (i32.sub (local.get $x0) (local.get $k)) (local.get $M)))
        (br_if $sdone (i32.ne (i32.load (i32.add (local.get $oldIds) (i32.mul (local.get $x0) (i32.const 4))))
                                (i32.load (i32.add (local.get $newIds) (i32.mul (i32.sub (local.get $x0) (local.get $k)) (i32.const 4))))))
        (local.set $x0 (i32.add (local.get $x0) (i32.const 1)))
        (br $s)))
    (local.get $x0)
    (if (result i32) (i32.and (i32.ge_u (local.get $x0) (local.get $N))
                              (i32.ge_u (i32.sub (local.get $x0) (local.get $k)) (local.get $M)))
      (then (i32.const 1)) (else (i32.const 0))))

  ;; ---- Myers forward pass, SIMD128 over k ---------------------------------
  ;; Same contract as $myers. Interior j=1..d-1 in groups of 4 lanes;
  ;; j=0, j=d and the remainder are scalar via $myersCell.
  (func $myersSimd (param $oldIds i32) (param $N i32) (param $newIds i32) (param $M i32)
        (result i32 i32)
    (local $rowPtrs i32) (local $d i32) (local $j i32) (local $k i32)
    (local $prev i32) (local $cur i32)
    (local $x0 i32) (local $term i32)
    (local $avec v128) (local $bvec v128) (local $kvec v128)
    (local $zeroV v128) (local $nM1V v128) (local $mM1V v128) (local $xc v128) (local $yc v128)
    (local $delv v128) (local $insv v128) (local $x0v v128)
    (local $m1 v128) (local $m2 v128) (local $tmp v128)
    (local $Ovec v128) (local $Nvec v128) (local $cm v128) (local $tmp2 v128)
    (local $mask i32) (local $ti i32) (local $ui i32)
    (local.set $rowPtrs (call $alloc (i32.mul (i32.add (i32.add (local.get $N) (local.get $M)) (i32.const 1)) (i32.const 4))))
    (global.set $vRows (local.get $rowPtrs))
    (local.set $zeroV (v128.const i32x4 0 0 0 0))
    (local.set $nM1V (i32x4.splat (i32.sub (local.get $N) (i32.const 1))))
    (local.set $mM1V (i32x4.splat (i32.sub (local.get $M) (i32.const 1))))
    ;; row 0: snake from (0,0)
    (local.set $cur (call $alloc (i32.const 16)))
    (i32.store (local.get $rowPtrs) (local.get $cur))
    (local.set $x0 (i32.const 0))
    (block $s0done
      (loop $s0
        (br_if $s0done (i32.ge_u (local.get $x0) (local.get $N)))
        (br_if $s0done (i32.ge_u (local.get $x0) (local.get $M)))
        (br_if $s0done (i32.ne (i32.load (i32.add (local.get $oldIds) (i32.mul (local.get $x0) (i32.const 4))))
                                (i32.load (i32.add (local.get $newIds) (i32.mul (local.get $x0) (i32.const 4))))))
        (local.set $x0 (i32.add (local.get $x0) (i32.const 1)))
        (br $s0)))
    (i32.store (local.get $cur) (local.get $x0))
    (if (i32.and (i32.ge_u (local.get $x0) (local.get $N)) (i32.ge_u (local.get $x0) (local.get $M)))
      (then (return (i32.const 0) (i32.const 0))))
    (local.set $d (i32.const 1))
    (block $dout
      (loop $dloop
        (br_if $dout (i32.gt_u (local.get $d) (i32.add (local.get $N) (local.get $M))))
        (local.set $prev (i32.load (i32.add (local.get $rowPtrs)
                                            (i32.mul (i32.sub (local.get $d) (i32.const 1)) (i32.const 4)))))
        (local.set $cur (call $alloc (i32.and (i32.add (i32.mul (i32.add (local.get $d) (i32.const 1)) (i32.const 4)) (i32.const 15)) (i32.const -16))))
        (i32.store (i32.add (local.get $rowPtrs) (i32.mul (local.get $d) (i32.const 4))) (local.get $cur))
        ;; j = 0 edge (k = -d): only insertion candidate
        (call $myersCell (local.get $prev) (local.get $oldIds) (local.get $N)
                         (local.get $newIds) (local.get $M) (local.get $d) (i32.const 0)
                         (i32.sub (i32.const 0) (local.get $d)))
        (local.set $term)
        (local.set $x0)
        (i32.store (local.get $cur) (local.get $x0))
        (if (local.get $term) (then (return (local.get $d) (i32.const 0))))
        ;; SIMD groups over j = 1, 5, 9, ... while j <= d-4
        ;; kvec lanes = 2*(j..j+3)-d; init at j=1, +8 per group (jvec dropped)
        (local.set $kvec (i32x4.sub (v128.const i32x4 2 4 6 8) (i32x4.splat (local.get $d))))
        (local.set $j (i32.const 1))
        (block $gout
          (loop $gloop
            (br_if $gout (i32.gt_s (local.get $j) (i32.sub (local.get $d) (i32.const 4))))
            (local.set $avec (v128.load align=1 (i32.add (local.get $prev) (i32.mul (i32.sub (local.get $j) (i32.const 1)) (i32.const 4)))))
            (local.set $bvec (v128.load align=1 (i32.add (local.get $prev) (i32.mul (local.get $j) (i32.const 4)))))
            ;; del = valid(A) ? A+1 : -1 ; valid = lt_u(A, N) alone (-1 is 0xFFFFFFFF)
            (local.set $m1 (i32x4.lt_u (local.get $avec) (i32x4.splat (local.get $N))))
            (local.set $delv (v128.bitselect (i32x4.add (local.get $avec) (i32x4.splat (i32.const 1)))
                                             (i32x4.splat (i32.const -1)) (local.get $m1)))
            ;; ins = valid(B) ? B : -1 ; valid = (B != -1) && (B - k <= M)
            (local.set $tmp (i32x4.sub (local.get $bvec) (local.get $kvec)))
            (local.set $m2 (v128.and (i32x4.ne (local.get $bvec) (i32x4.splat (i32.const -1)))
                                     (i32x4.le_u (local.get $tmp) (i32x4.splat (local.get $M)))))
            (local.set $insv (v128.bitselect (local.get $bvec)
                                             (i32x4.splat (i32.const -1)) (local.get $m2)))
            (local.set $x0v (i32x4.max_s (local.get $delv) (local.get $insv)))
            ;; store pre-snake values; snaking lanes are fixed up below
            (v128.store align=1 (i32.add (local.get $cur) (i32.mul (local.get $j) (i32.const 4))) (local.get $x0v))
            (local.set $tmp2 (i32x4.sub (local.get $x0v) (local.get $kvec)))
            (local.set $xc (i32x4.min_s (i32x4.max_s (local.get $x0v) (local.get $zeroV)) (local.get $nM1V)))
            (local.set $yc (i32x4.min_s (i32x4.max_s (local.get $tmp2) (local.get $zeroV)) (local.get $mM1V)))
            ;; vectorised snake check: gather oldIds[x], newIds[y] per lane
            (local.set $Ovec (v128.const i32x4 0 0 0 0))
            (local.set $Nvec (v128.const i32x4 0 0 0 0))
            ;; lane 0
            (local.set $ti (i32x4.extract_lane 0 (local.get $xc)))
            (local.set $ui (i32x4.extract_lane 0 (local.get $yc)))
            (local.set $Ovec (v128.load32_lane 0 (i32.add (local.get $oldIds) (i32.mul (local.get $ti) (i32.const 4))) (local.get $Ovec)))
            (local.set $Nvec (v128.load32_lane 0 (i32.add (local.get $newIds) (i32.mul (local.get $ui) (i32.const 4))) (local.get $Nvec)))
            ;; lane 1
            (local.set $ti (i32x4.extract_lane 1 (local.get $xc)))
            (local.set $ui (i32x4.extract_lane 1 (local.get $yc)))
            (local.set $Ovec (v128.load32_lane 1 (i32.add (local.get $oldIds) (i32.mul (local.get $ti) (i32.const 4))) (local.get $Ovec)))
            (local.set $Nvec (v128.load32_lane 1 (i32.add (local.get $newIds) (i32.mul (local.get $ui) (i32.const 4))) (local.get $Nvec)))
            ;; lane 2
            (local.set $ti (i32x4.extract_lane 2 (local.get $xc)))
            (local.set $ui (i32x4.extract_lane 2 (local.get $yc)))
            (local.set $Ovec (v128.load32_lane 2 (i32.add (local.get $oldIds) (i32.mul (local.get $ti) (i32.const 4))) (local.get $Ovec)))
            (local.set $Nvec (v128.load32_lane 2 (i32.add (local.get $newIds) (i32.mul (local.get $ui) (i32.const 4))) (local.get $Nvec)))
            ;; lane 3
            (local.set $ti (i32x4.extract_lane 3 (local.get $xc)))
            (local.set $ui (i32x4.extract_lane 3 (local.get $yc)))
            (local.set $Ovec (v128.load32_lane 3 (i32.add (local.get $oldIds) (i32.mul (local.get $ti) (i32.const 4))) (local.get $Ovec)))
            (local.set $Nvec (v128.load32_lane 3 (i32.add (local.get $newIds) (i32.mul (local.get $ui) (i32.const 4))) (local.get $Nvec)))
            ;; mask of lanes whose snake advances >= 1 step; keep only checkable lanes
            (local.set $mask (i32x4.bitmask (i32x4.eq (local.get $Ovec) (local.get $Nvec))))
            ;; checkable = x in [0,N) and y in [0,M), as unsigned compares (-1 is huge)
            (local.set $cm (v128.and (i32x4.lt_u (local.get $x0v) (i32x4.splat (local.get $N)))
                                     (i32x4.lt_u (local.get $tmp2) (i32x4.splat (local.get $M)))))
            (local.set $mask (i32.and (local.get $mask) (i32x4.bitmask (local.get $cm))))
            (if (i32.ne (local.get $mask) (i32.const 0))
              (then
                ;; lane 0 fixup
                (if (i32.and (local.get $mask) (i32.const 1))
                  (then
                    (local.set $x0 (i32.add (i32x4.extract_lane 0 (local.get $x0v)) (i32.const 1)))
                    (local.set $k (i32.sub (i32.mul (local.get $j) (i32.const 2)) (local.get $d)))
                    (block $f0d
                      (loop $f0l
                        (br_if $f0d (i32.ge_u (local.get $x0) (local.get $N)))
                        (br_if $f0d (i32.ge_u (i32.sub (local.get $x0) (local.get $k)) (local.get $M)))
                        (br_if $f0d (i32.ne (i32.load (i32.add (local.get $oldIds) (i32.mul (local.get $x0) (i32.const 4))))
                                                (i32.load (i32.add (local.get $newIds) (i32.mul (i32.sub (local.get $x0) (local.get $k)) (i32.const 4))))))
                        (local.set $x0 (i32.add (local.get $x0) (i32.const 1)))
                        (br $f0l)))
                    (i32.store (i32.add (local.get $cur) (i32.mul (local.get $j) (i32.const 4))) (local.get $x0))
                    (if (i32.and (i32.ge_u (local.get $x0) (local.get $N)) (i32.ge_u (i32.sub (local.get $x0) (local.get $k)) (local.get $M)))
                      (then (nop)))))
                ;; lane 1 fixup
                (if (i32.and (local.get $mask) (i32.const 2))
                  (then
                    (local.set $x0 (i32.add (i32x4.extract_lane 1 (local.get $x0v)) (i32.const 1)))
                    (local.set $k (i32.sub (i32.mul (i32.add (local.get $j) (i32.const 1)) (i32.const 2)) (local.get $d)))
                    (block $f1d
                      (loop $f1l
                        (br_if $f1d (i32.ge_u (local.get $x0) (local.get $N)))
                        (br_if $f1d (i32.ge_u (i32.sub (local.get $x0) (local.get $k)) (local.get $M)))
                        (br_if $f1d (i32.ne (i32.load (i32.add (local.get $oldIds) (i32.mul (local.get $x0) (i32.const 4))))
                                                (i32.load (i32.add (local.get $newIds) (i32.mul (i32.sub (local.get $x0) (local.get $k)) (i32.const 4))))))
                        (local.set $x0 (i32.add (local.get $x0) (i32.const 1)))
                        (br $f1l)))
                    (i32.store (i32.add (local.get $cur) (i32.mul (i32.add (local.get $j) (i32.const 1)) (i32.const 4))) (local.get $x0))
                    (if (i32.and (i32.ge_u (local.get $x0) (local.get $N)) (i32.ge_u (i32.sub (local.get $x0) (local.get $k)) (local.get $M)))
                      (then (nop)))))
                ;; lane 2 fixup
                (if (i32.and (local.get $mask) (i32.const 4))
                  (then
                    (local.set $x0 (i32.add (i32x4.extract_lane 2 (local.get $x0v)) (i32.const 1)))
                    (local.set $k (i32.sub (i32.mul (i32.add (local.get $j) (i32.const 2)) (i32.const 2)) (local.get $d)))
                    (block $f2d
                      (loop $f2l
                        (br_if $f2d (i32.ge_u (local.get $x0) (local.get $N)))
                        (br_if $f2d (i32.ge_u (i32.sub (local.get $x0) (local.get $k)) (local.get $M)))
                        (br_if $f2d (i32.ne (i32.load (i32.add (local.get $oldIds) (i32.mul (local.get $x0) (i32.const 4))))
                                                (i32.load (i32.add (local.get $newIds) (i32.mul (i32.sub (local.get $x0) (local.get $k)) (i32.const 4))))))
                        (local.set $x0 (i32.add (local.get $x0) (i32.const 1)))
                        (br $f2l)))
                    (i32.store (i32.add (local.get $cur) (i32.mul (i32.add (local.get $j) (i32.const 2)) (i32.const 4))) (local.get $x0))
                    (if (i32.and (i32.ge_u (local.get $x0) (local.get $N)) (i32.ge_u (i32.sub (local.get $x0) (local.get $k)) (local.get $M)))
                      (then (nop)))))
                ;; lane 3 fixup
                (if (i32.and (local.get $mask) (i32.const 8))
                  (then
                    (local.set $x0 (i32.add (i32x4.extract_lane 3 (local.get $x0v)) (i32.const 1)))
                    (local.set $k (i32.sub (i32.mul (i32.add (local.get $j) (i32.const 3)) (i32.const 2)) (local.get $d)))
                    (block $f3d
                      (loop $f3l
                        (br_if $f3d (i32.ge_u (local.get $x0) (local.get $N)))
                        (br_if $f3d (i32.ge_u (i32.sub (local.get $x0) (local.get $k)) (local.get $M)))
                        (br_if $f3d (i32.ne (i32.load (i32.add (local.get $oldIds) (i32.mul (local.get $x0) (i32.const 4))))
                                                (i32.load (i32.add (local.get $newIds) (i32.mul (i32.sub (local.get $x0) (local.get $k)) (i32.const 4))))))
                        (local.set $x0 (i32.add (local.get $x0) (i32.const 1)))
                        (br $f3l)))
                    (i32.store (i32.add (local.get $cur) (i32.mul (i32.add (local.get $j) (i32.const 3)) (i32.const 4))) (local.get $x0))
                    (if (i32.and (i32.ge_u (local.get $x0) (local.get $N)) (i32.ge_u (i32.sub (local.get $x0) (local.get $k)) (local.get $M)))
                      (then (nop)))))))
            ;; termination on final values (lowest j wins); also catches
            ;; zero-snake terminal cells whose pre-snake x0 is already (N, M).
            ;; Pre-filter: only lanes with x==N can terminate. If no fixup ran,
            ;; $x0v/$tmp2 are already final; else reload from the row.
            (if (i32.eqz (local.get $mask))
              (then
                (local.set $mask (i32x4.bitmask (i32x4.eq (local.get $x0v) (i32x4.splat (local.get $N)))))
                (if (i32.ne (local.get $mask) (i32.const 0))
                  (then
                    (local.set $mask (i32x4.bitmask (v128.and (i32x4.eq (local.get $x0v) (i32x4.splat (local.get $N)))
                                                               (i32x4.eq (local.get $tmp2) (i32x4.splat (local.get $M))))))
                    (if (i32.ne (local.get $mask) (i32.const 0))
                      (then (return (local.get $d) (i32.add (local.get $j) (i32.ctz (local.get $mask)))))))))
              (else
                (local.set $x0v (v128.load align=1 (i32.add (local.get $cur) (i32.mul (local.get $j) (i32.const 4)))))
                (local.set $tmp2 (i32x4.sub (local.get $x0v) (local.get $kvec)))
                (local.set $mask (i32x4.bitmask (v128.and (i32x4.eq (local.get $x0v) (i32x4.splat (local.get $N)))
                                                           (i32x4.eq (local.get $tmp2) (i32x4.splat (local.get $M))))))
                (if (i32.ne (local.get $mask) (i32.const 0))
                  (then (return (local.get $d) (i32.add (local.get $j) (i32.ctz (local.get $mask))))))))
            (local.set $kvec (i32x4.add (local.get $kvec) (v128.const i32x4 8 8 8 8)))
            (local.set $j (i32.add (local.get $j) (i32.const 4)))
            (br $gloop)))
        ;; scalar remainder: j .. d-1
        (block $rout
          (loop $rloop
            (br_if $rout (i32.ge_u (local.get $j) (local.get $d)))
            (local.set $k (i32.sub (i32.mul (local.get $j) (i32.const 2)) (local.get $d)))
            (call $myersCell (local.get $prev) (local.get $oldIds) (local.get $N)
                             (local.get $newIds) (local.get $M) (local.get $d) (local.get $j) (local.get $k))
            (local.set $term)
            (local.set $x0)
            (i32.store (i32.add (local.get $cur) (i32.mul (local.get $j) (i32.const 4))) (local.get $x0))
            (if (local.get $term) (then (return (local.get $d) (local.get $j))))
            (local.set $j (i32.add (local.get $j) (i32.const 1)))
            (br $rloop)))
        ;; j = d edge (k = d): only deletion candidate
        (call $myersCell (local.get $prev) (local.get $oldIds) (local.get $N)
                         (local.get $newIds) (local.get $M) (local.get $d) (local.get $d) (local.get $d))
        (local.set $term)
        (local.set $x0)
        (i32.store (i32.add (local.get $cur) (i32.mul (local.get $d) (i32.const 4))) (local.get $x0))
        (if (local.get $term) (then (return (local.get $d) (local.get $d))))
        (local.set $d (i32.add (local.get $d) (i32.const 1)))
        (br $dloop)))
    (unreachable))
)
