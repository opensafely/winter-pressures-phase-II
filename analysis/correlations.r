# Calculate correlations between every pair of measures within each practice,
# then summarise the results across practices and create a heatmap.
# USAGE: Rscript analysis/correlations.r
# Options
# --test uses test data

# Load packages and shared helpers for reading data and parsing command-line
# options.
library(dplyr)
library(glue)
library(ggplot2)
library(tidyr)
source("analysis/utils.r")
source("analysis/parse_args.r")

# --------- Load and reshape data ----------------------------------------

# Read the single practice-level respiratory output and the practice-level
# output generated from the practice-subgroup appointments pipeline.
input_paths <- c(
  resp = glue(
    "output/practice_measures_resp{config$appt_suffix}/",
    "proc_practice_measures"
  ),
  appts_table = glue(
    "output/practice_subgroup_measures_appts_table{config$appt_suffix}/",
    "proc_practice_subgroup_measures"
  )
)

# Convert measure names to character and combine both inputs into one
# long-format data frame.
measures <- lapply(input_paths, function(input_path) {

  read_write("read", input_path, file_type = "arrow") %>%
    mutate(measure = as.character(measure))
}) %>%
  bind_rows()

# Keep the identifiers and rate needed for the analysis, then reshape the data
# so each measure becomes a column. Exclude the pandemic interval, which is
# labelled "During" in the preprocessed data. The files should contain one
# value for each practice, interval, and measure.
measure_values <- measures %>%
  filter(
    !measure %in% c("rsv_specific", "flu_specific"),
    pandemic != "During"
  ) %>%
  select(practice_pseudo_id, interval_start, measure, Rate_per_1000_per_wday) %>%
  pivot_wider(
    names_from = measure,
    values_from = Rate_per_1000_per_wday,
  )

# Identify the measure columns, excluding the practice and interval identifiers.
measure_names <- setdiff(
  names(measure_values),
  c("practice_pseudo_id", "interval_start")
)

print(glue("Data loaded for {length(unique(measure_values$practice_pseudo_id))} practices"))
print(glue("Measures: {paste(measure_names, collapse = ', ')}"))

# --------- Calculate correlations ---------------------------------------

# Split the data by practice so correlations are calculated independently for
# each practice over its sequence of intervals.
correlation_results <- lapply(

  split(measure_values, measure_values$practice_pseudo_id),
  function(practice_df) {
    # Generate every unique pair of measures for this practice.
    pairs <- combn(measure_names, 2, simplify = FALSE)

    lapply(pairs, function(measure_pair) {
      # Use only intervals where both measures are present. At least two
      # overlapping intervals are required to calculate a correlation.
      pair_df <- practice_df %>%
        select(all_of(measure_pair)) %>%
        drop_na()

      n_overlap <- nrow(pair_df)
      if (n_overlap < 2) {
        return(NULL)
      }

      # Calculate both linear (Pearson) and rank-based (Spearman)
      # correlations for this practice and measure pair.
      tibble(
        practice_pseudo_id = practice_df$practice_pseudo_id[[1]],
        measure_1 = measure_pair[[1]],
        measure_2 = measure_pair[[2]],
        pearson_r = cor(pair_df[[measure_pair[[1]]]], pair_df[[measure_pair[[2]]]], method = "pearson"),
        spearman_r = cor(pair_df[[measure_pair[[1]]]], pair_df[[measure_pair[[2]]]], method = "spearman"),
        n_overlap = n_overlap
      )
    }) %>%
      bind_rows()
  }
) %>%
  bind_rows()

# Combine the practice-level results, then calculate the mean, standard
# deviation, median, lower quartile (LQ), and upper quartile (UQ) of each
# correlation type across practices for each measure pair.
print(glue("Correlations calculated for {length(unique(correlation_results$practice_pseudo_id))} practices"))
summary_correlations <- correlation_results %>%
  group_by(measure_1, measure_2) %>%
  summarise(
    n_practices = n(),
    mean_pearson_r = mean(pearson_r, na.rm = TRUE),
    sd_pearson_r = sd(pearson_r, na.rm = TRUE),
    median_pearson_r = median(pearson_r, na.rm = TRUE),
    lq_pearson_r = quantile(pearson_r, 0.25, na.rm = TRUE),
    uq_pearson_r = quantile(pearson_r, 0.75, na.rm = TRUE),
    mean_spearman_r = mean(spearman_r, na.rm = TRUE),
    sd_spearman_r = sd(spearman_r, na.rm = TRUE),
    median_spearman_r = median(spearman_r, na.rm = TRUE),
    lq_spearman_r = quantile(spearman_r, 0.25, na.rm = TRUE),
    uq_spearman_r = quantile(spearman_r, 0.75, na.rm = TRUE),
    mean_n_overlap = mean(n_overlap),
    .groups = "drop"
  ) %>%
  arrange(measure_1, measure_2)

# Round numeric values for the printed and exported table. Keep the full
# precision in summary_correlations for the heatmaps.
summary_correlations_table <- summary_correlations %>%
  mutate(across(where(is.numeric), ~ round(.x, 4)))

print(summary_correlations_table)

# Save the summary table as a CSV for downstream use.
output_path <- glue(
  "output/practice_measures_correlations{config$appt_suffix}/",
  "correlations"
)
read_write(
  "write",
  output_path,
  file_type = "csv",
  df = summary_correlations_table
)

print(glue("Correlations summary written to {output_path}"))

# --------- Create heatmap -----------------------------------------------

# Create the complete symmetric correlation matrix for a selected correlation
# type by adding reverse pairs and a diagonal of 1s.
make_heatmap_values <- function(correlation_column) {
  bind_rows(
    summary_correlations %>%
      transmute(
        measure_1,
        measure_2,
        correlation = .data[[correlation_column]]
      ),
    summary_correlations %>%
      transmute(
        measure_1 = measure_2,
        measure_2 = measure_1,
        correlation = .data[[correlation_column]]
      ),
    tibble(
      measure_1 = measure_names,
      measure_2 = measure_names,
      correlation = 1
    )
  )
}

# Draw a heatmap for a selected correlation type. Missing values are shown in
# grey where no valid correlation could be calculated.
create_heatmap <- function(heatmap_values, title, fill_label) {
  ggplot(
    heatmap_values,
    aes(x = measure_1, y = measure_2, fill = correlation)
  ) +
    geom_tile() +
    geom_text(aes(label = round(correlation, 2)), size = 3) +
    scale_fill_gradient2(
      low = "#2166ac",
      mid = "white",
      high = "#b2182b",
      midpoint = 0,
      limits = c(-1, 1),
      na.value = "grey90"
    ) +
    coord_equal() +
    labs(
      title = title,
      x = NULL,
      y = NULL,
      fill = fill_label
    ) +
    theme_minimal() +
    theme(
      axis.text.x = element_text(angle = 45, hjust = 1, vjust = 1),
      panel.grid = element_blank()
    )
}

# Create the output directory if needed and save both correlation heatmaps as
# PNGs.
output_dir <- glue(
  "output/practice_measures_correlations{config$appt_suffix}"
)
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)

pearson_heatmap <- create_heatmap(
  make_heatmap_values("mean_pearson_r"),
  "Mean Pearson correlations between measures",
  "Pearson r"
)
ggsave(
  filename = glue(
    "{output_dir}/correlations_pearson_heatmap{config$test_suffix}.png"
  ),
  plot = pearson_heatmap,
  width = 12,
  height = 10,
  units = "in",
  dpi = 300
)

spearman_heatmap <- create_heatmap(
  make_heatmap_values("mean_spearman_r"),
  "Mean Spearman correlations between measures",
  "Spearman rho"
)
ggsave(
  filename = glue(
    "{output_dir}/correlations_spearman_heatmap{config$test_suffix}.png"
  ),
  plot = spearman_heatmap,
  width = 12,
  height = 10,
  units = "in",
  dpi = 300
)
