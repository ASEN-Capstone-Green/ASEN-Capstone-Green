clc;
clear;
close all;

%% flags
% plot the storage cap line (makes the storage plot hard to read, since
% the cap is much larger than the storage used)
PLOT_CAP_BITS = 1;
% on by default, as rerunning the sim can take some time
SAVE_FIGS = 1;
% "nominal" or "large" (large applies LargeObjectFactor to raw camera data)
SIM_CASE = "large";

%% sim settings (everything else comes from the spreadsheet)
budget_xlsx = "Data_Processing_Budget.xlsx";
rng_seed = 1;                % fixed seed -> repeatable missed passes/requests

storage_capacity_bits = 8*32e9;   % drive under test (bits), 32 GB
sim_start_doy = 177;         % day of year to start sim (Jan 1 = 1)
sim_range_days = 28;         % days (first ~2 days are warm-up for storage)
dt_s = 5;                    % step size [s]; keep well below pass lengths
orbit.altitude = 600;        % km, selects the pass CSV (600-800 km mission)

request_latency_s = 0;       % s from processed packet on the ground to
                             % the raw request being onboard (0 = same pass)
obj_per_day_override = 600;   % e.g. 120 or 600 for the sweep; [] = sheet

%% parameters from Data_Hyperparams
hp = load_hyperparams(budget_xlsx);
obj_detects_per_day = hpget(hp, "Nominal ObjPerDay");
avg_data_window_s   = hpget(hp, "ObjWindow_s");
large_obj_factor    = hpget(hp, "LargeObjectFactor");
cam_keep_after_dl_s = hpget(hp, "After Downlink (hrs)") * 3600;
cam_keep_max_s      = hpget(hp, "After Collection (hrs)") * 3600;
hk_retention_s      = cam_keep_max_s;   % housekeeping: 48 h from collection
raw_window_limit    = hpget(hp, "Daily Raw Window Limit (count)");
gsp_miss_rate       = hpget(hp, "PassMissRate");
pass_acq_s          = hpget(hp, "Acqu Time/pass (s)");
comms.downlink_data_rate = hpget(hp, "Downlink Rate (kbps)") * 1e3;
comms.link_efficiency    = hpget(hp, "Link Efficiency");
raw_requests_per_day = hpget(hp, "Raw Requests/day");
raw_request_clip_s   = hpget(hp, "Clip length/request (s)");
capacity_req_GB      = hpget(hp, "Capacity (GB)");

if ~isempty(obj_per_day_override)
    obj_detects_per_day = obj_per_day_override;
end

%% data rates from the Data_Budget sheet
src = load_data_budget(budget_xlsx, "Data_Budget");
disp(src(:, ["dir","subsystem","name","packet_bits","rate_hz", ...
    "gate","gate_duty"]));

raw  = aggregate_rates(src(src.dir == "in", :));
proc = aggregate_rates(src(src.dir == "out", :));
if SIM_CASE == "large"
    raw.obs_bps = raw.obs_bps * large_obj_factor;
    raw.per_obs_bits = raw.per_obs_bits * large_obj_factor;
end

% the sheet's payload duty cycle should match the observation model here
cam = src(src.dir == "in" & src.gate == "observation", :);
sim_cam_duty = obj_detects_per_day * avg_data_window_s / 86400;
if ~isempty(cam) && abs(cam.duty(1) - sim_cam_duty) > 1e-3
    warning("Sheet payload duty %.4f ~= sim duty %.4f (detects/day x window).", ...
        cam.duty(1), sim_cam_duty);
end

%% downlink windows
dt_fmt = "dd/MM/uuuu HH:mm:ss.SSS";
dt_opts = {"TimeZone","UTC","Format",dt_fmt};

gsp_csv_name = sprintf("%dkmDownlinkWindows.csv", orbit.altitude);
gsp_csv_dir = "../shared-model-data/gsp-csvs";
gsp_tbl = readmatrix(fullfile(gsp_csv_dir, gsp_csv_name));

pass_start_s = gsp_tbl(:,1); % unix time
passlens = gsp_tbl(:,2);     % s

% Place the requested day of year in a year covered by the CSV. Adding the
% range as a duration handles a window that crosses New Year's.
all_gsp_starts = datetime(pass_start_s,'ConvertFrom','posixtime',dt_opts{:});
all_gsp_ends = all_gsp_starts + seconds(passlens);
csv_start = min(all_gsp_starts);
csv_end = max(all_gsp_ends);
sim_start = NaT('TimeZone','UTC','Format',dt_fmt);
sim_end = NaT('TimeZone','UTC','Format',dt_fmt);
for candidate_year = year(csv_start):year(csv_end)
    candidate_start = datetime(candidate_year,1,1,'TimeZone','UTC', ...
        'Format',dt_fmt) + days(sim_start_doy - 1);
    candidate_end = candidate_start + days(sim_range_days);
    if candidate_start >= csv_start && candidate_end <= csv_end
        sim_start = candidate_start;
        sim_end = candidate_end;
        break;
    end
end
if isnat(sim_start)
    error('No complete simulation window for day %d and %d days exists in the CSV date range.', ...
        sim_start_doy, sim_range_days);
end

% keep passes overlapping the sim interval
in_sim_range = all_gsp_starts <= sim_end & all_gsp_ends >= sim_start;
gsp_starts = all_gsp_starts(in_sim_range);
gsp_ends = all_gsp_ends(in_sim_range);

% link acquisition: the first pass_acq_s of every pass carries no data
gsp_starts = gsp_starts + seconds(pass_acq_s);
usable = gsp_ends > gsp_starts;
gsp_starts = gsp_starts(usable);
gsp_ends = gsp_ends(usable);

rng(rng_seed);
num_passes = numel(gsp_starts);
missed_passes = false(num_passes,1);
missed_passes(randperm(num_passes, round(gsp_miss_rate*num_passes))) = true;

%% object observations
% We don't control when objects cross the FOV, so windows are placed
% randomly and can overlap; overlapping windows add data (more pixel
% events on the sensor).
num_events = round(obj_detects_per_day * sim_range_days);
window_s = seconds(sim_end - sim_start);
latest_start_s = window_s - avg_data_window_s;

t_obs = sort(rand(num_events,1) * latest_start_s);
obsrv_starts = sim_start + seconds(t_obs);
obsrv_ends = obsrv_starts + seconds(avg_data_window_s);
num_obs = numel(obsrv_starts);

% daily raw-window limit: past the limit in a sim day, detections still
% produce processed packets but no full-frame raw is stored
obs_store = true(num_obs,1);
day_idx = floor(t_obs / 86400);
for d = unique(day_idx)'
    idx = find(day_idx == d);
    if numel(idx) > raw_window_limit
        obs_store(idx(raw_window_limit+1:end)) = false;
    end
end

% raw requests, picked among windows that were stored
obs_requested = false(num_obs,1);
stored_idx = find(obs_store);
n_req = min(numel(stored_idx), round(raw_requests_per_day * sim_range_days));
obs_requested(stored_idx(randperm(numel(stored_idx), n_req))) = true;
obs_request_bits = raw.obs_bps * raw_request_clip_s;   % Inf -> whole window

%% run the simulation
cfg.sim_start = sim_start;
cfg.sim_end = sim_end;
cfg.dt_s = dt_s;
cfg.capacity_bits = storage_capacity_bits;
cfg.hk_retention_s = hk_retention_s;
cfg.cam_keep_after_dl_s = cam_keep_after_dl_s;
cfg.cam_keep_max_s = cam_keep_max_s;
cfg.downlink_rate_bps = comms.downlink_data_rate * comms.link_efficiency;
cfg.request_latency_s = request_latency_s;
cfg.pass_starts = gsp_starts;
cfg.pass_ends = gsp_ends;
cfg.missed_passes = missed_passes;
cfg.obs_starts = obsrv_starts;
cfg.obs_ends = obsrv_ends;
cfg.obs_requested = obs_requested;
cfg.obs_request_bits = obs_request_bits;
cfg.obs_store = obs_store;
cfg.raw = raw;
cfg.proc = proc;

[log, summary] = simulate_storage(cfg);

%% plot the results
t = log.TimeUTC;
figure('Units', 'normalized', 'Position', [0.05 0.1 0.9 0.8]);
sgtitle(sprintf("Data Volume Estimate (%s case, %d km, %.1f kbps effective, " + ...
    "camera raw %g h after downlink / %g h max)", SIM_CASE, orbit.altitude, ...
    cfg.downlink_rate_bps/1e3, cam_keep_after_dl_s/3600, cam_keep_max_s/3600));

subplot(3,1,1); grid on; hold on;
area(t, [log.RawHKBits, log.RawCamBits, log.RawRequestedBits, ...
    log.ProcQueueBits] / 8e9, 'LineStyle', 'none');
leg = ["Raw housekeeping","Raw camera (unrequested)", ...
    "Raw camera (requested, pending)","Processed queue"];
if PLOT_CAP_BITS
    yline(storage_capacity_bits/8e9, '--k', 'LineWidth', 1.5);
    leg(end+1) = sprintf("Capacity (%.2f GB)", storage_capacity_bits/8e9);
end
legend(leg, Location="northwest");
ylabel("Storage (GB)");

subplot(3,1,2); grid on; hold on;
plot(t, cumsum(log.GenProcBits)/1e6, 'LineWidth', 1.5);
plot(t, cumsum(log.DownlinkProcBits)/1e6, 'LineWidth', 1.5);
plot(t, cumsum(log.DownlinkRawBits)/1e6, 'LineWidth', 1.5);
plot(t, cumsum(log.ExpiredRequestedBits)/1e6, 'LineWidth', 1.5);
legend("Processed generated","Processed downlinked", ...
    "Requested raw downlinked","Requested raw expired", Location="northwest");
ylabel("Cumulative (Mb)");

subplot(3,1,3); grid on; hold on;
plot(t, log.ProcQueueBits/1e3, 'LineWidth', 1.5);
for i = find(missed_passes)'
    xline(gsp_starts(i), '--k', 'LineWidth', 1);
end
if any(missed_passes)
    legend("Processed backlog","Missed pass", Location="northwest");
end
ylabel("Processed backlog (kb)");
xlabel("Time (UTC)");

if SAVE_FIGS
    print(sprintf("data-vol-estimate-%s-%dkm-%dobj", SIM_CASE, ...
        orbit.altitude, round(obj_detects_per_day)), '-dpng', '-r600');
end

%% metrics
nd = sim_range_days;
fprintf("\n=== %s case, %d km, %g objects/day ===\n", SIM_CASE, ...
    orbit.altitude, obj_detects_per_day);
fprintf("\n--- generation (per day) ---------------------------------\n");
fprintf("Raw:       sheet %8.2f Gb   sim %8.2f Gb\n", ...
    sum(src.bits_per_day_sheet(src.dir=="in"))/1e9, sum(log.GenRawBits)/nd/1e9);
fprintf("Processed: sheet %8.2f Mb   sim %8.2f Mb\n", ...
    sum(src.bits_per_day_sheet(src.dir=="out"))/1e6, sum(log.GenProcBits)/nd/1e6);
fprintf("Raw windows not stored (over %d/day limit): %d\n", ...
    raw_window_limit, summary.n_not_stored);

dl_cap = cfg.downlink_rate_bps * summary.usable_pass_s;
fprintf("\n--- downlink (per day) -----------------------------------\n");
fprintf("Usable pass time:     %8.1f s (after %g s acquisition/pass, misses)\n", ...
    summary.usable_pass_s/nd, pass_acq_s);
fprintf("Downlink capacity:    %8.2f Mb\n", dl_cap/nd/1e6);
fprintf("Processed sent:       %8.2f Mb (%.0f%% of capacity)\n", ...
    sum(log.DownlinkProcBits)/nd/1e6, 100*sum(log.DownlinkProcBits)/dl_cap);
fprintf("Requested raw sent:   %8.2f Mb\n", sum(log.DownlinkRawBits)/nd/1e6);
fprintf("Margin for raw:       %8.2f Mb  = %.1f s of camera video\n", ...
    (dl_cap - sum(log.DownlinkProcBits))/nd/1e6, ...
    (dl_cap - sum(log.DownlinkProcBits))/nd/raw.obs_bps);

fprintf("\n--- raw requests ------------------------------------------\n");
fprintf("Requested %d windows (%.1f Mb total)\n", summary.n_requested, ...
    summary.req_bits_target/1e6);
fprintf("  delivered %d, expired before delivery %d, still pending %d\n", ...
    summary.n_req_delivered, summary.n_req_lost, summary.n_req_pending);

lat = summary.proc_latency_s(~isnan(summary.proc_latency_s));
fprintf("\n--- storage / latency -------------------------------------\n");
fprintf("Peak storage:  %.2f GB (drive %.0f GB, sheet requirement %.1f GB)\n", ...
    max(log.StorageBits)/8e9, storage_capacity_bits/8e9, capacity_req_GB);
fprintf("Raw evicted early (storage full): %.0f bits\n", sum(log.EvictedBits));
fprintf("Processed dropped:                %.0f bits\n", sum(log.DroppedProcBits));
fprintf("Detection -> ground latency (processed): median %.1f h, max %.1f h\n", ...
    median(lat)/3600, max(lat)/3600);

%% local functions
function r = aggregate_rates(T)
% Sum the sheet's packets into the rate buckets the sim uses.
    bps = T.packet_bits .* T.rate_hz .* T.gate_duty;
    r.cont_bps     = sum(bps(T.gate == "continuous"));
    r.obs_bps      = sum(bps(T.gate == "observation"));
    r.pass_bps     = sum(bps(T.gate == "pass"));
    r.per_obs_bits = sum(T.packet_bits(T.gate == "perobservation") .* ...
                         T.gate_duty(T.gate == "perobservation"));
end

function v = hpget(hp, label, which)
% Value for a Data_Hyperparams label. which = 1 nominal (default), 2 worst.
    if nargin < 3, which = 1; end
    key = char(lower(regexprep(strtrim(string(label)), '\s+', ' ')));
    if ~isKey(hp, key)
        error("Data_Hyperparams has no numeric value labelled '%s'.", label);
    end
    vals = hp(key);
    v = vals(which);
end