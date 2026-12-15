process DEEPTMHMM {
    tag "$meta.id"
    label 'process_medium_chunk'
    label 'process_gpu' // DeepTMHMM auto-detects GPU via torch.cuda.is_available() -- no CLI flag,
                         // see params.use_gpu / docs/software-setup.md.

    // Set container to use for this process
    container 'ghcr.io/omatheuspimenta/deeptmhmm:1.0'
    // container 'deeptmhmm:baseline' // local dev build

    input:
    tuple val(meta), path(fasta)
    path deeptmhmm_weights // softwares_dir/DeepTMHMM/DeepTMHMM-Academic-License-v1.0 -- DTU/BioLib model weights
                            // (CC BY-NC-SA 4.0 academic license, not baked into the image)

    output:
    tuple val(meta), path("results/*"), emit: predictions
    tuple val(meta), path("results")  , emit: results_dir // whole directory, for DEEPTMHMM_MERGE to fan back in across chunks
    path "versions.yml"                , emit: versions

    script:
    def prefix = task.ext.prefix ?: "${meta.id}"
    // predict.py sets torch's thread count to os.cpu_count(): every core of the host,
    // whatever the task was given. By default that is left exactly as it is, because the
    // thread count changes the published embeddings at the floating-point level. Only on
    // CPU, and only if --deeptmhmm_cpu_threads N was set (task.ext.cpu_threads, see
    // conf/base.config), os.cpu_count() is overridden to N for predict.py alone -- on a
    // real 300-protein chunk this gave identical topologies/GFF3 with 5 of 300 embedding
    // files differing bitwise, in 836s at 6 threads vs ~3.75h at the host's 256.
    def threads = task.ext.use_gpu ? null : task.ext.cpu_threads
    def predict = threads ?
        "python -c \"import os, sys; os.cpu_count = lambda: ${threads}; sys.argv = ['predict.py', '--fasta', '\${task_dir}/${fasta}', '--output-dir', '\${task_dir}/results']; exec(compile(open('predict.py').read(), 'predict.py', 'exec'))\"" :
        "python predict.py --fasta \"\${task_dir}/${fasta}\" --output-dir \"\${task_dir}/results\""
    // Singularity/Apptainer run the image read-only, so the weights can't be symlinked into
    // /opt/deeptmhmm. Instead, mirror /opt/deeptmhmm into a task-local directory of
    // symlinks, link the weights in there and run predict.py from it: same code and weights,
    // resolved from the CWD exactly as before. Docker still runs the exact original lines.
    def ro_image = workflow.containerEngine in ['singularity', 'apptainer']
    def code_dir = ro_image ? '"\${task_dir}/deeptmhmm_code"' : '/opt/deeptmhmm'
    def set_task_dir = ro_image ? 'task_dir=\$PWD && mkdir deeptmhmm_code && ln -s /opt/deeptmhmm/* deeptmhmm_code/' : 'task_dir=\$PWD'
    """
    # Nextflow's docker profile runs containers as the host UID, which has no
    # passwd entry in the image and thus no \$HOME -- point it at the task work
    # dir (always writable) so matplotlib doesn't warn about an unwritable
    # ~/.config/matplotlib.
    export HOME=\$PWD
    export MPLCONFIGDIR=\$PWD
    ${set_task_dir}

    # predict.py resolves its 8 weight files (5 CV checkpoints + 3 ESM1b files)
    # by bare relative filename in the CWD, with no --model-dir-style override
    # (unlike deeploc2/signalp6) -- so it must be run from /opt/deeptmhmm/ with
    # the real weights symlinked in there first.
    for f in deeptmhmm_cv_0.model deeptmhmm_cv_1.model deeptmhmm_cv_2.model \\
             deeptmhmm_cv_3.model deeptmhmm_cv_4.model esm_model_args.pt \\
             esm_model_alphabet.pt esm_model_state_dict.pt; do
        ln -sfn "\$(realpath "\${task_dir}/${deeptmhmm_weights}/\${f}")" ${code_dir}/\${f}
    done

    # predict.py also creates --output-dir itself and errors if it already exists.
    cd ${code_dir}
    ${predict}
    cd "\${task_dir}"

    mv results/TMRs.gff3 results/${prefix}_deeptmhmm.gff3
    mv results/predicted_topologies.3line results/${prefix}_predicted_topologies.3line

    # Hardcoded: predict.py has no --version flag (only --fasta/--output-dir),
    # and DeepTMHMM is vendored as source, not pip installed. 1.0 matches the
    # DTU/BioLib "DeepTMHMM 1.0 - Academic Version" release this was vendored from.
    cat <<-END_VERSIONS > versions.yml
    "${task.process}":
        deeptmhmm: 1.0
    END_VERSIONS
    """
}
