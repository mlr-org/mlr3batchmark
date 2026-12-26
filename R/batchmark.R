#' @title Benchmark Experiments on Batch Systems
#'
#' @description
#' This function provides the functionality to leave the interface of \CRANpkg{mlr3} for the computation
#' of benchmark experiments and switch over to \CRANpkg{batchtools} for a more fine grained control over
#' the execution.
#'
#' `batchmark()` populates a [batchtools::ExperimentRegistry] with jobs in a [mlr3::benchmark()] fashion.
#' Each combination of [mlr3::Task] and [mlr3::Resampling] defines a [batchtools::Problem],
#' each [mlr3::Learner] is an [batchtools::Algorithm].
#'
#' After the jobs have been submitted and are terminated, results can be collected with [reduceResultsBatchmark()]
#' which returns a [mlr3::BenchmarkResult] and thus to return to the interface of \CRANpkg{mlr3}.
#'
#' @inheritParams mlr3::benchmark
#' @param reg [batchtools::ExperimentRegistry].
#' @param renv_project `character(1)`\cr
#' Path to a renv project.
#' If not `NULL`, the renv project is activated in the job environment.
#'
#' @return [data.table::data.table()] with ids of created jobs (invisibly).
#' @export
#' @examples
#' tasks = list(mlr3::tsk("iris"), mlr3::tsk("sonar"))
#' learners = list(mlr3::lrn("classif.featureless"), mlr3::lrn("classif.rpart"))
#' resamplings = list(mlr3::rsmp("cv", folds = 3), mlr3::rsmp("holdout"))
#'
#' design = mlr3::benchmark_grid(
#'   tasks = tasks,
#'   learners = learners,
#'   resamplings = resamplings
#' )
#'
#' reg = batchtools::makeExperimentRegistry(NA)
#' batchmark(design, reg = reg)
#' batchtools::submitJobs(reg = reg)
#'
#' reduceResultsBatchmark(reg = reg)
batchmark = function(design, store_models = FALSE, reg = batchtools::getDefaultRegistry(), renv_project = NULL) {
  design = as.data.table(assert_data_frame(design, min.rows = 1L))
  assert_names(names(design), must.include = c("task", "learner", "resampling"))
  assert_flag(store_models)
  batchtools::assertRegistry(reg, class = "ExperimentRegistry", writeable = TRUE, sync = TRUE, running.ok = FALSE)
  if (!is.null(renv_project)) {
    require_namespaces("renv")
    assert_directory_exists(renv_project)
  }

  assert_list(design$task, "Task")
  assert_list(design$learner, "Learner")
  assert_list(design$resampling, "Resampling")

  # add worker algorithm
  if (!test_subset(reg$algorithms, "run_learner")) {
    stopf("No additional algorithms may be defined in the registry")
  }

  if ("run_learner" %nin% reg$algorithms) {
    batchtools::addAlgorithm("run_learner", fun = run_learner, reg = reg)
  }

  # set hashes and metadata
  set(design, j = "task_hash", value = map_chr(design$task, "hash"))
  set(design, j = "learner_hash", value = map_chr(design$learner, "hash"))
  set(design, j = "resampling_hash", value = map_chr(design$resampling, "hash"))

  # expand with param values
  if (is.null(design$param_values)) {
    design$param_values = list()
  } else {
    design$param_values = list(assert_param_values(design$param_values, n_learners = length(design$learner)))
    task = learner = resampling = NULL
    design = design[,
      list(task, learner, resampling, param_values = unlist(get("param_values"), recursive = FALSE)),
      by = c("learner_hash", "task_hash", "resampling_hash")
    ]
  }
  set(design, j = "param_values_hash", value = map_chr(design$param_values, calculate_hash))
  set(design, j = "task_id", value = map_chr(design$task, "id"))
  set(design, j = "learner_id", value = map_chr(design$learner, "id"))
  set(design, j = "resampling_id", value = map_chr(design$resampling, "id"))
  set(design, j = "iters", value = map_int(design$resampling, "iters"))

  # register missing problems
  new_tasks = which(!duplicated(design$task_hash) & design$task_hash %nin% reg$problems)
  for (i in new_tasks) {
    batchtools::addProblem(design$task_hash[i], data = design$task[[i]], reg = reg)
  }

  # export missing resamplings, learners, and param values in a single batch
  exports = batchtools::batchExport(reg = reg)$name
  new_resamplings = which(!duplicated(design$resampling_hash) & design$resampling_hash %nin% exports)
  new_learners = which(!duplicated(design$learner_hash) & design$learner_hash %nin% exports)
  new_param_values = which(!duplicated(design$param_values_hash) & design$param_values_hash %nin% exports)

  to_export = c(
    set_names(design$resampling[new_resamplings], design$resampling_hash[new_resamplings]),
    set_names(design$learner[new_learners], design$learner_hash[new_learners]),
    set_names(design$param_values[new_param_values], design$param_values_hash[new_param_values])
  )
  if (length(to_export) > 0L) {
    to_export = to_export[!duplicated(names(to_export))]
    batchtools::batchExport(export = to_export, reg = reg)
  }

  make_algo_design = function(tab) {
    data.table(
      learner_hash = tab$learner_hash,
      learner_id = tab$learner_id,
      param_values_hash = tab$param_values_hash,
      store_models = store_models,
      renv_project = renv_project
    )
  }

  # group by (task_hash, resampling_hash) and compute canonical algorithm signature per problem group
  design[, "prob_group" := .GRP, by = c("task_hash", "resampling_hash")]
  set(design, j = "algo_pair", value = paste(design$learner_hash, design$param_values_hash, sep = ":"))

  prob_meta = design[,
    list(
      task_hash = get("task_hash")[1L],
      task_id = get("task_id")[1L],
      resampling_hash = get("resampling_hash")[1L],
      resampling_id = get("resampling_id")[1L],
      iters = get("iters")[1L],
      algo_key = paste(sort(get("algo_pair")), collapse = "\n")
    ),
    by = "prob_group"
  ]

  # batch problem groups sharing the same algorithm design into crossprod calls;
  # merge remaining singleton problem groups that share (task_hash, iters) via bind
  prob_meta[, "algo_count" := .N, by = "algo_key"]
  crossprod_meta = prob_meta[get("algo_count") > 1L]
  singleton_meta = prob_meta[get("algo_count") == 1L]
  if (nrow(singleton_meta) > 0L) {
    singleton_meta[, "task_iters_count" := .N, by = c("task_hash", "iters")]
    crossprod_meta = rbind(crossprod_meta, singleton_meta[get("task_iters_count") == 1L], fill = TRUE)
    bind_meta = singleton_meta[get("task_iters_count") > 1L]
  } else {
    bind_meta = singleton_meta
  }

  ids = list()

  for (ak in unique(crossprod_meta$algo_key)) {
    sub_meta = crossprod_meta[list(ak), on = "algo_key"]
    algo_design = make_algo_design(design[list(sub_meta$prob_group[1L]), on = "prob_group"])
    ti_groups = split(sub_meta, by = c("task_hash", "iters"))
    prob_designs = map(ti_groups, function(x) x[, c("task_hash", "task_id", "resampling_hash", "resampling_id")])
    names(prob_designs) = map_chr(ti_groups, function(x) x$task_hash[1L])
    repls = map_int(ti_groups, function(x) x$iters[1L])

    ids[[length(ids) + 1L]] = batchtools::addExperiments(
      prob.designs = prob_designs,
      algo.designs = list(run_learner = algo_design),
      repls = repls,
      combine = "crossprod",
      reg = reg
    )
  }

  if (nrow(bind_meta) > 0L) {
    for (ti_group in split(bind_meta, by = c("task_hash", "iters"))) {
      tab = design[list(ti_group$prob_group), on = "prob_group"]
      prob_design = tab[, c("task_hash", "task_id", "resampling_hash", "resampling_id")]
      algo_design = make_algo_design(tab)

      ids[[length(ids) + 1L]] = batchtools::addExperiments(
        prob.designs = set_names(list(prob_design), ti_group$task_hash[1L]),
        algo.designs = list(run_learner = algo_design),
        repls = ti_group$iters[1L],
        combine = "bind",
        reg = reg
      )
    }
  }

  # name jobs belonging to the same resampling with a unique identifier
  update_job_names(reg)

  invisible(rbindlist(ids, use.names = FALSE))
}
