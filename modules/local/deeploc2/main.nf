process DEEPLOC2 {
    tag "$meta.id"
    label 'process_medium_chunk'
    label 'process_gpu' // DeepLoc2 supports GPU execution; see params.use_gpu / docs/software-setup.md

    // Set container to use for this process
    container 'ghcr.io/omatheuspimenta/deeploc2:1.0.0'
    // container 'deeploc2:baseline' // local dev build

    input:
    tuple val(meta), path(fasta)
    path deeploc2_models // softwares_dir/DeepLoc2/DeepLoc2/models -- DTU model checkpoints (license-gated, not baked into the image)
    path torch_cache      // softwares_dir/DeepLoc2/torch_cache -- ESM1b base encoder weights (fair-esm, not baked into the image)

    output:
    tuple val(meta), path("results/*.csv"), emit: predictions
    tuple val(meta), path("results")      , emit: results_dir // whole directory, for DEEPLOC2_MERGE to fan back in across chunks
    path "versions.yml"                   , emit: versions

    script:
    def args = task.ext.args ?: ''
    def prefix = task.ext.prefix ?: "${meta.id}"
    def device = task.ext.use_gpu ? 'cuda' : 'cpu'
    // On CPU, torch otherwise starts one thread per host core in every task -- dozens of
    // concurrent chunk tasks then oversubscribe the machine. Pinning it to the task's own
    // CPUs leaves the output unchanged (a real 300-sequence chunk gave a byte-identical
    // CSV at 6 vs 64 threads, 689s vs 669s). The GPU path is left exactly as it was.
    def cpu_threads = task.ext.use_gpu ? '' : "export OMP_NUM_THREADS=${task.cpus}"
    // Singularity/Apptainer run the image read-only, so the symlink into /opt/deeploc2 below
    // can't be created there. Instead, run a task-local copy of the (source-only, ~60K)
    // DeepLoc2 package with the staged models linked inside it, first on PYTHONPATH:
    // same code and weights, pkg_resources just resolves them from the copy. Docker still
    // runs the exact original line.
    def link_models = workflow.containerEngine in ['singularity', 'apptainer'] ?
        "mkdir -p deeploc2_pkg && cp -r /opt/deeploc2/DeepLoc2 deeploc2_pkg/ && rm -rf deeploc2_pkg/DeepLoc2/models && ln -sfn \$(realpath ${deeploc2_models}) deeploc2_pkg/DeepLoc2/models && export PYTHONPATH=\"\$PWD/deeploc2_pkg\${PYTHONPATH:+:\$PYTHONPATH}\"" :
        "ln -sfn \$(realpath ${deeploc2_models}) /opt/deeploc2/DeepLoc2/models"
    """
    mkdir -p results/

    # Nextflow's docker profile runs containers as the host UID, which has no
    # passwd entry in the image and thus no \$HOME -- point it at the task work
    # dir (always writable) so matplotlib/huggingface don't warn about an
    # unwritable ~/.cache.
    export HOME=\$PWD
    export MPLCONFIGDIR=\$PWD

    # DeepLoc2's package_data model checkpoints and torch hub's checkpoint cache
    # are both resolved from fixed, code-relative locations (pkg_resources /
    # \$TORCH_HOME) rather than a CLI flag -- symlink the staged inputs there
    # instead of baking the license-gated/oversized weights into the image.
    ${link_models}
    export TORCH_HOME=\$(realpath ${torch_cache})
    ${cpu_threads}

    deeploc2 -f ${fasta} -o results/ -m Fast -d ${device} ${args}
    mv results/results_*.csv results/${prefix}_deeploc2.csv

    # Hardcoded: DeepLoc2 is vendored as source (see docker/deeploc2/), not pip
    # installed, so there's no package metadata to query at runtime. 1.0.0 is
    # the version pinned in softwares/DeepLoc2/env.yml and DeepLoc2.egg-info.
    cat <<-END_VERSIONS > versions.yml
    "${task.process}":
        deeploc2: 1.0.0
    END_VERSIONS
    """
}
