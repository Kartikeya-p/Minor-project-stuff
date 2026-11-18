%% EV Fleet Integration Project
% sweep_fleet_scale.m   (NEW FILE)
%
% Fleet-size (penetration) sweep. For every value in `scales`:
%   1. builds the hourly-power, vehicle-constrained coordinated schedule for
%      scale x 75 EVs (periodic-24h objective, same model as
%      optimize_ev_ga_scaled.m),
%   2. scales the uncoordinated schedule,
%   3. runs baseline / uncoordinated / coordinated through OpenDSS
%      (same LoadMult handling, status=fixed EV loads, multi-bus EV placement
%      and self-checks as run_opendss_three_cases_scaled.m),
% and writes ONE comparison table and three plots.
%
% Coordinated schedule: by default the valley-filling (iterative best
% response) schedule, which earlier runs showed is identical to the exact QP
% optimum and to the GA result. Set runGA = true to run the GA (seeded) at
% every scale as well; it is slower and has so far not improved on the seed.
%
% Requires: MATLAB R2018b+, OpenDSS COM. Global Optimization Toolbox only if
% runGA = true.
% Does not overwrite earlier results: all outputs start with "sweep_".

clear;
clc;
close all;

%% 1. CONFIGURATION
projectDir = 'C:\Users\Lenovo\Desktop\Project';
masterFile = fullfile(projectDir, 'IEEE13Nodeckt.dss');
resultsDir = fullfile(projectDir, 'result');

fleetFile    = fullfile(resultsDir, 'ev_fleet_energy_validation.csv');
baselineFile = fullfile(resultsDir, 'baseline_24h.csv');
uncoordFile  = fullfile(resultsDir, 'uncoordinated_ev_schedule_48h.csv');   % the x1 file

scales = [1 5 10 20 40];          % each fleet-CSV record stands for `scale` EVs
runGA  = false;                   % true: also run the seeded GA at every scale
gaPop = 120;  gaGen = 150;  gaStall = 40;
w.var = 1.0;  w.range = 0.25;  w.peak = 10.0;      % GA objective weights

nHours = 48;
nPhases = 3;
chargerKW = 3.3;                  % per real vehicle

evBuses    = {'634', '671', '675', '692'};
evBusShare = [0.25, 0.25, 0.25, 0.25];

tolFeederKW  = 1.0;               % baseline reproduction tolerances
tolVoltagePU = 5e-4;
vLimitLow    = 0.95;              % p.u. lower voltage limit
tolEnergy    = 1e-6;
rngSeed      = 42;

for f = {fleetFile, baselineFile, uncoordFile, masterFile}
    if ~isfile(f{1}), error('File not found: %s', f{1}); end
end
if abs(sum(evBusShare) - 1) > 1e-9 || numel(evBusShare) ~= numel(evBuses)
    error('evBusShare must have one entry per bus and sum to 1.');
end
if runGA && exist('ga', 'file') ~= 2
    error('runGA = true needs the Global Optimization Toolbox.');
end
rng(rngSeed, 'twister');

%% 2. READ AND CHECK INPUTS
fleet = readtable(fleetFile);
B     = readtable(baselineFile);

reqFleet = {'EV_ID','ArrivalHour','DepartureHour','InitialEnergy_kWh','TargetEnergy_kWh'};
if ~all(ismember(reqFleet, fleet.Properties.VariableNames))
    error('Fleet CSV must contain: %s', strjoin(reqFleet, ', '));
end
reqB = {'Hour','LoadMultiplier','Feeder_kW'};
if ~all(ismember(reqB, B.Properties.VariableNames))
    error('baseline_24h.csv must contain: %s', strjoin(reqB, ', '));
end

[bh, bo] = sort(double(B.Hour(:)));
if ~isequal(bh', 0:23)
    error('baseline_24h.csv must contain Hour = 0..23 once each.');
end
baseline24  = double(B.Feeder_kW(bo));
loadMult24  = double(B.LoadMultiplier(bo));
hasCsvVolt  = all(ismember({'MinVoltage_pu','MaxVoltage_pu'}, B.Properties.VariableNames));
if hasCsvVolt
    csvMinV = double(B.MinVoltage_pu(bo));
    csvMaxV = double(B.MaxVoltage_pu(bo));
end

nEV        = height(fleet);
arrival    = round(double(fleet.ArrivalHour(:)));
departure  = round(double(fleet.DepartureHour(:)));
reqBase    = max(0, double(fleet.TargetEnergy_kWh(:)) - double(fleet.InitialEnergy_kWh(:)));
if any(~isfinite([arrival; departure; reqBase])) || any(arrival < 0) || ...
        any(departure > nHours) || any(departure <= arrival)
    error('Invalid fleet data: need 0 <= arrival < departure <= 48.');
end
winLen = departure - arrival;
if any(winLen > 24)
    error('periodic24 evaluation needs every connection window <= 24 h.');
end
if any(reqBase > chargerKW .* winLen + 1e-9)
    error('Some EVs cannot receive their energy at %.2f kW before departure.', chargerKW);
end

if ismember('Phase', fleet.Properties.VariableNames)
    phase = round(double(fleet.Phase(:)));
    if any(~ismember(phase, 1:nPhases)), error('Fleet Phase must be 1, 2 or 3.'); end
else
    phase = mod((1:nEV)' - 1, nPhases) + 1;           % round robin (ASSUMPTION)
end

[hr, P_unc1] = read_ev_schedule(uncoordFile, inf);
if numel(hr) ~= nHours, error('Uncoordinated schedule must have 48 rows.'); end

slots = 0:nHours-1;
Wlog  = slots >= arrival & slots < departure;
Wd    = double(Wlog);
idx   = find(Wlog);
Fold  = [eye(24), eye(24)];
slotToEval = mod(slots, 24)' + 1;
baselineEval = baseline24(:);
ref.var   = max(mean((baselineEval - mean(baselineEval)).^2), eps);
ref.std   = sqrt(ref.var);
ref.range = max(max(baselineEval) - min(baselineEval), eps);
ref.peak  = max(baselineEval);

fprintf('Fleet records: %d | scales: %s | EVs: %s\n', nEV, mat2str(scales), mat2str(scales*nEV));

%% 3. BUILD THE COORDINATED AND UNCOORDINATED SCHEDULES FOR EVERY SCALE
nS = numel(scales);
schedGA  = cell(nS, 1);       % 48 x 3 (kW per phase)
schedUnc = cell(nS, 1);
energyKWh = zeros(nS, 1);
maxAggEV  = zeros(nS, 1);
estRange  = zeros(nS, 1);
estStd    = zeros(nS, 1);
fitInit   = nan(nS, 1);
fitFinal  = nan(nS, 1);
feasibleAll = false(nS, 1);

for s = 1:nS
    k = scales(s);
    cap = chargerKW * k;
    req = reqBase * k;
    fprintf('\n--- Scale x%d (%d EVs) ---\n', k, k*nEV);

    P = greedy_valley_fill(baselineEval, Fold, slotToEval, Wd, req, cap, 8);
    fitness = @(x) schedule_fitness(x, idx, nEV, nHours, Wd, req, cap, ...
        baselineEval, Fold, ref, w);
    fitInit(s) = fitness(P(idx)');
    fitFinal(s) = fitInit(s);

    if runGA
        nVar = numel(idx);
        P0 = build_contiguous(arrival, nEV, nHours, req, arrival, departure, cap);
        initPop = zeros(gaPop, nVar);
        initPop(1, :) = P(idx)';
        initPop(2, :) = P0(idx)';
        for r = 3:gaPop
            if r <= round(0.5*gaPop)
                initPop(r, :) = min(max(P(idx)' + 0.25*cap*randn(1, nVar), 0), cap);
            else
                initPop(r, :) = cap * rand(1, nVar);
            end
        end
        opts = optimoptions('ga', 'Display', 'off', 'PopulationSize', gaPop, ...
            'MaxGenerations', gaGen, 'MaxStallGenerations', gaStall, ...
            'FunctionTolerance', 1e-10, 'InitialPopulationMatrix', initPop, ...
            'EliteCount', max(2, round(0.05*gaPop)), 'UseVectorized', false);
        [xB, fB] = ga(fitness, nVar, [], [], [], [], zeros(nVar,1), cap*ones(nVar,1), [], opts);
        P = decode_schedule(xB, idx, nEV, nHours, Wd, req, cap);
        fitFinal(s) = fB;
        fprintf('GA fitness: initial %.8f -> final %.8f\n', fitInit(s), fB);
    end

    % Vehicle-level validation
    delivered = sum(P, 2);
    ok = all(abs(delivered - req) <= tolEnergy) && max(P(:)) <= cap + 1e-9 && ...
         sum(sum(P .* (1 - Wd))) <= 1e-9 && min(P(:)) >= -1e-12;
    feasibleAll(s) = ok;
    if ~ok
        error('Scale x%d: schedule violates energy / power / window constraints.', k);
    end
    fprintf('Feasible: all %d records (max group power %.2f kW, limit %.2f kW)\n', ...
        nEV, max(P(:)), cap);

    Pph = zeros(nHours, nPhases);
    for p = 1:nPhases
        Pph(:, p) = sum(P(phase == p, :), 1)';
    end
    schedGA{s}  = Pph;
    schedUnc{s} = P_unc1 * k;

    ev = sum(Pph, 2);
    L24 = baseline24 + ev(1:24) + ev(25:48);
    energyKWh(s) = sum(req);
    maxAggEV(s) = max(ev);
    estRange(s) = max(L24) - min(L24);
    estStd(s) = std(L24);

    writetable(table((0:nHours-1)', Pph(:,1), Pph(:,2), Pph(:,3), 'VariableNames', ...
        {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'}), ...
        fullfile(resultsDir, sprintf('sweep_schedule_GA_x%d.csv', k)));
end

%% 4. START OPENDSS, CREATE EV LOADS, SELF-CHECK
fprintf('\nStarting OpenDSS COM engine...\n');
try
    DSSObj = actxserver('OpenDSSEngine.DSS');
catch ME
    error('Could not create the OpenDSS COM object: %s', ME.message);
end
if ~DSSObj.Start(0)
    delete(DSSObj);
    error('OpenDSS engine failed to start.');
end
cleanupObj = onCleanup(@() releaseOpenDSS(DSSObj)); %#ok<NASGU>
txt = DSSObj.Text;
txt.Command = ['Compile "' masterFile '"'];
ckt = DSSObj.ActiveCircuit;
if isempty(ckt.Name), error('No active circuit after compiling %s.', masterFile); end
txt.Command = 'Set Mode=Snapshot';
txt.Command = 'Set ControlMode=Static';
txt.Command = 'Set MaxControlIter=30';

allBuses = lower(string(ckt.AllBusNames(:)));
for b = 1:numel(evBuses)
    if ~any(allBuses == lower(string(evBuses{b})))
        error('Bus %s not found in the circuit.', evBuses{b});
    end
    ckt.SetActiveBus(evBuses{b});
    kv = double(ckt.ActiveBus.kVBase);
    if ~isfinite(kv) || kv <= 0, error('Could not read kVBase of bus %s.', evBuses{b}); end
    fprintf('EV bus %s: %.4f kV phase-to-neutral, share %.2f\n', evBuses{b}, kv, evBusShare(b));
    for p = 1:3
        txt.Command = sprintf(['New Load.EV_%s_P%d phases=1 bus1=%s.%d conn=wye ' ...
            'model=1 kV=%.6f kW=0 kvar=0 status=fixed'], evBuses{b}, p, evBuses{b}, p, kv);
    end
end
txt.Command = 'Set LoadMult=1';
ckt.Solution.Solve;
nodeInfo = get_node_info(ckt, evBuses);
nodeInfo.buses = evBuses;
nodeInfo.share = evBusShare;

loadMult48 = loadMult24(mod(hr, 24) + 1);
zero48 = zeros(nHours, 3);
zero24 = zeros(24, 3);

Rb48 = solve_case(txt, ckt, nodeInfo, zero48, loadMult48, 'Baseline 48 h');
Rb24 = solve_case(txt, ckt, nodeInfo, zero24, loadMult24, 'Baseline periodic 24 h');

fprintf('\n=========== SELF-CHECK: no-EV OpenDSS vs baseline_24h.csv ===========\n');
dKW = max(abs(Rb48.kW(1:24) - baseline24), [], 'omitnan');
fprintf('Feeder kW max |diff| = %.4f kW', dKW);
if dKW <= tolFeederKW, fprintf('  -> PASS\n'); else, fprintf('  -> CHECK\n'); end
if hasCsvVolt
    dMin = max(abs(Rb48.vmin(1:24) - csvMinV), [], 'omitnan');
    dMax = max(abs(Rb48.vmax(1:24) - csvMaxV), [], 'omitnan');
    fprintf('Min-voltage max |diff| = %.5f pu | max-voltage max |diff| = %.5f pu', dMin, dMax);
    if dMin <= tolVoltagePU && dMax <= tolVoltagePU, fprintf('  -> PASS\n'); else, fprintf('  -> CHECK\n'); end
end

%% 5. RUN EVERY SCALE THROUGH OPENDSS
Ru48 = cell(nS, 1);  Rg48 = cell(nS, 1);
Ru24 = cell(nS, 1);  Rg24 = cell(nS, 1);
for s = 1:nS
    k = scales(s);
    evU = schedUnc{s};   evG = schedGA{s};
    Ru48{s} = solve_case(txt, ckt, nodeInfo, evU, loadMult48, sprintf('x%d uncoordinated 48 h', k));
    Rg48{s} = solve_case(txt, ckt, nodeInfo, evG, loadMult48, sprintf('x%d GA 48 h', k));
    Ru24{s} = solve_case(txt, ckt, nodeInfo, evU(1:24,:) + evU(25:48,:), loadMult24, sprintf('x%d uncoordinated 24 h', k));
    Rg24{s} = solve_case(txt, ckt, nodeInfo, evG(1:24,:) + evG(25:48,:), loadMult24, sprintf('x%d GA 24 h', k));
end
txt.Command = 'Set LoadMult=1';

%% 6. RESULTS TABLE
pct = @(a, b) 100 * (a - b) ./ b;
[basePeak, baseRange, baseStd] = series_stats(Rb24.kW);
baseMinV = min(Rb48.vmin);  baseMaxV = max(Rb48.vmax);  baseMinVEV = min(Rb48.vEV);

uPeak = zeros(nS,1); uRange = uPeak; uStd = uPeak; gPeak = uPeak; gRange = uPeak; gStd = uPeak;
uMinV = uPeak; gMinV = uPeak; uMaxV = uPeak; gMaxV = uPeak; uMinVEV = uPeak; gMinVEV = uPeak;
allConv = false(nS, 1);
kw24GA = zeros(24, nS);
for s = 1:nS
    [uPeak(s), uRange(s), uStd(s)] = series_stats(Ru24{s}.kW);
    [gPeak(s), gRange(s), gStd(s)] = series_stats(Rg24{s}.kW);
    uMinV(s) = min(Ru48{s}.vmin);   gMinV(s) = min(Rg48{s}.vmin);
    uMaxV(s) = max(Ru48{s}.vmax);   gMaxV(s) = max(Rg48{s}.vmax);
    uMinVEV(s) = min(Ru48{s}.vEV);  gMinVEV(s) = min(Rg48{s}.vEV);
    allConv(s) = all([Ru48{s}.converged; Rg48{s}.converged; Ru24{s}.converged; Rg24{s}.converged]);
    kw24GA(:, s) = Rg24{s}.kW;
end

T = table();
T.Scale = scales(:);
T.NumEVs = scales(:) * nEV;
T.EVEnergy_kWh = energyKWh;
T.EVEnergyShare_pct = 100 * energyKWh / sum(baseline24);
T.MaxAggregateEV_kW = maxAggEV;
T.Baseline_Peak_kW = basePeak * ones(nS,1);
T.Baseline_Range_kW = baseRange * ones(nS,1);
T.Baseline_Std_kW = baseStd * ones(nS,1);
T.Unc_Peak_kW = uPeak;      T.GA_Peak_kW = gPeak;
T.Unc_Range_kW = uRange;    T.GA_Range_kW = gRange;
T.Unc_Std_kW = uStd;        T.GA_Std_kW = gStd;
T.GA_PeakVsUnc_pct = pct(gPeak, uPeak);
T.GA_RangeVsUnc_pct = pct(gRange, uRange);
T.GA_StdVsUnc_pct = pct(gStd, uStd);
T.GA_RangeVsBaseline_pct = pct(gRange, baseRange);
T.GA_StdVsBaseline_pct = pct(gStd, baseStd);
T.Unc_MinV_pu = uMinV;      T.GA_MinV_pu = gMinV;      T.Baseline_MinV_pu = baseMinV * ones(nS,1);
T.Unc_MaxV_pu = uMaxV;      T.GA_MaxV_pu = gMaxV;      T.Baseline_MaxV_pu = baseMaxV * ones(nS,1);
T.Unc_MinV_EVbuses_pu = uMinVEV;  T.GA_MinV_EVbuses_pu = gMinVEV;
T.Unc_BelowLimit = uMinV < vLimitLow;
T.GA_BelowLimit = gMinV < vLimitLow;
T.EstGA_Range_kW = estRange;
T.EstGA_Std_kW = estStd;
T.Fitness_Initial = fitInit;
T.Fitness_Final = fitFinal;
T.AllFeasible = feasibleAll;
T.AllConverged = allConv;

disp(T(:, {'Scale','NumEVs','EVEnergyShare_pct','Unc_Peak_kW','GA_Peak_kW', ...
    'GA_Range_kW','GA_RangeVsBaseline_pct','GA_Std_kW','GA_StdVsBaseline_pct', ...
    'Unc_MinV_pu','GA_MinV_pu'}));
fprintf('Periodic 24 h figures (fleet repeated daily); voltages over 48 snapshots.\n');
fprintf('Baseline: peak %.1f kW, range %.1f kW, std %.1f kW, Vmin %.4f, Vmax %.4f\n', ...
    basePeak, baseRange, baseStd, baseMinV, baseMaxV);
fprintf('Std uses MATLAB std (N-1). Negative %% = lower than the reference case.\n');

outTable = fullfile(resultsDir, 'sweep_fleet_scale_results.csv');
writetable(T, outTable);

%% 7. PLOTS
nEVs = scales(:) * nEV;

f1 = figure('Name', 'Sweep: flattening vs fleet size', 'Color', 'w');
plot(nEVs, pct(uRange, baseRange), 'o--', 'LineWidth', 1.2); hold on;
plot(nEVs, pct(gRange, baseRange), 's-', 'LineWidth', 1.4);
plot(nEVs, pct(uStd, baseStd), 'o:', 'LineWidth', 1.2);
plot(nEVs, pct(gStd, baseStd), 's-.', 'LineWidth', 1.4);
yline(0, 'k-');
set(gca, 'XScale', 'log');
xlabel('Number of EVs'); ylabel('Change vs no-EV baseline (%)');
title('OpenDSS: Load Range and Std vs Fleet Size (periodic 24 h)');
legend('Range, uncoordinated', 'Range, GA', 'Std, uncoordinated', 'Std, GA', 'Location', 'best');
grid on;
saveas(f1, fullfile(resultsDir, 'sweep_flattening_vs_fleet.png'));

f2 = figure('Name', 'Sweep: voltage vs fleet size', 'Color', 'w');
plot(nEVs, uMinV, 'o--', 'LineWidth', 1.2); hold on;
plot(nEVs, gMinV, 's-', 'LineWidth', 1.4);
plot(nEVs, baseMinV * ones(nS,1), 'k:', 'LineWidth', 1.0);
yline(vLimitLow, 'r--', '0.95 p.u.');
set(gca, 'XScale', 'log');
xlabel('Number of EVs'); ylabel('System minimum phase-node voltage (p.u.)');
title('OpenDSS: Minimum Voltage vs Fleet Size');
legend('Uncoordinated', 'GA coordinated', 'No EVs', 'Location', 'best');
grid on;
saveas(f2, fullfile(resultsDir, 'sweep_voltage_vs_fleet.png'));

f3 = figure('Name', 'Sweep: GA feeder profiles', 'Color', 'w');
plot((0:23)', Rb24.kW, 'k-', 'LineWidth', 1.8); hold on;
leg = {'No EVs'};
for s = 1:nS
    plot((0:23)', kw24GA(:, s), '-', 'LineWidth', 1.2);
    leg{end+1} = sprintf('GA, %d EVs', scales(s)*nEV); %#ok<SAGROW>
end
xlabel('Hour of day'); ylabel('Feeder real power (kW)');
title('OpenDSS Feeder Power with GA-Coordinated Charging, by Fleet Size');
legend(leg, 'Location', 'best'); grid on; xlim([0 23]);
saveas(f3, fullfile(resultsDir, 'sweep_GA_profiles_by_fleet.png'));

fprintf('\nSaved:\n%s\n%s\n%s\n%s\n', outTable, ...
    fullfile(resultsDir, 'sweep_flattening_vs_fleet.png'), ...
    fullfile(resultsDir, 'sweep_voltage_vs_fleet.png'), ...
    fullfile(resultsDir, 'sweep_GA_profiles_by_fleet.png'));
fprintf(['\nScope: snapshot power flows; feeder loads follow baseline_24h LoadMultiplier; ' ...
    'EVs lumped at buses %s; same fleet assumed every day. The baseline ' ...
    'self-check above must PASS.\n'], strjoin(evBuses, ', '));

%% LOCAL FUNCTION: PEAK / RANGE / STD OF A SERIES
function [pk, rg, sd] = series_stats(x)
    x = x(isfinite(x));
    pk = max(x);
    rg = max(x) - min(x);
    sd = std(x);
end

%% LOCAL FUNCTION: READ AND VALIDATE AN EV SCHEDULE CSV
function [hr, P] = read_ev_schedule(file, maxPhaseKW)
    S = readtable(file);
    req = {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'};
    if ~all(ismember(req, S.Properties.VariableNames))
        error('%s must contain: %s', file, strjoin(req, ', '));
    end
    [hr, ord] = sort(double(S.Hour(:)));
    P = double([S.Phase1_kW(:), S.Phase2_kW(:), S.Phase3_kW(:)]);
    P = P(ord, :);
    if ~isequal(hr', 0:47)
        error('%s must contain Hour = 0..47 exactly once each.', file);
    end
    if any(~isfinite(P(:))) || any(P(:) < -1e-8)
        error('%s contains NaN/Inf or negative power.', file);
    end
    if any(P(:) > maxPhaseKW + 1e-6)
        error('%s exceeds the per-phase limit of %.2f kW.', file, maxPhaseKW);
    end
    P(P < 0) = 0;
end

%% LOCAL FUNCTION: NODE NAMES / PHASE-NODE MASK / EV-BUS NODE INDICES
function info = get_node_info(ckt, evBuses)
    names = string(ckt.AllNodeNames(:));
    vpu = double(ckt.AllBusVmagPu(:));
    if numel(names) ~= numel(vpu) || isempty(names)
        error('AllNodeNames and AllBusVmagPu are inconsistent or empty.');
    end
    nodeNum = nan(numel(names), 1);
    for k = 1:numel(names)
        s = char(names(k));
        d = find(s == '.', 1, 'last');
        if ~isempty(d)
            nodeNum(k) = str2double(s(d+1:end));
        end
    end
    info.names = names;
    info.nodeNum = nodeNum;
    info.phaseMask = nodeNum >= 1 & nodeNum <= 3;
    info.idxEV = nan(numel(evBuses), 3);
    for b = 1:numel(evBuses)
        for p = 1:3
            k = find(strcmpi(names, sprintf('%s.%d', evBuses{b}, p)), 1);
            if ~isempty(k)
                info.idxEV(b, p) = k;
            end
        end
    end
end

%% LOCAL FUNCTION: READ RESULTS OF THE CURRENT SOLUTION
function [kw, vmin, vmax, vEV] = read_results(ckt, info)
    tp = double(ckt.TotalPower(:));
    kw = abs(tp(1));
    vpu = double(ckt.AllBusVmagPu(:));
    vv = vpu(info.phaseMask);
    vv = vv(isfinite(vv) & vv > 0);
    vmin = min(vv);
    vmax = max(vv);
    ii = info.idxEV(~isnan(info.idxEV));
    vE = vpu(ii);
    vE = vE(isfinite(vE) & vE > 0);
    if isempty(vE)
        vEV = NaN;
    else
        vEV = min(vE);
    end
end

%% LOCAL FUNCTION: SOLVE ONE CASE (one snapshot per row)
function R = solve_case(txt, ckt, info, evKW, loadMult, label)
    n = size(evKW, 1);
    R.kW = nan(n, 1);
    R.vmin = nan(n, 1);
    R.vmax = nan(n, 1);
    R.vEV = nan(n, 1);
    R.converged = false(n, 1);
    fprintf('Running %s (%d snapshots)...\n', label, n);
    for k = 1:n
        txt.Command = sprintf('Set LoadMult=%.8f', loadMult(k));
        for b = 1:numel(info.buses)
            for p = 1:3
                txt.Command = sprintf('Edit Load.EV_%s_P%d kW=%.8f kvar=0', ...
                    info.buses{b}, p, evKW(k, p) * info.share(b));
            end
        end
        ckt.Solution.Solve;
        if ~ckt.Solution.Converged
            warning('%s: power flow did not converge at row %d.', label, k);
            continue;
        end
        R.converged(k) = true;
        [R.kW(k), R.vmin(k), R.vmax(k), R.vEV(k)] = read_results(ckt, info);
    end
end

%% LOCAL CLEANUP FUNCTION
function releaseOpenDSS(DSSObj)
    try
        delete(DSSObj);
    catch
    end
end

%% LOCAL FUNCTION: PROJECT A SCHEDULE ONTO THE FEASIBLE SET
% Rows: 0 <= p <= cap on the connection window, 0 elsewhere, sum(p) = req.
function P = project_schedule(X, Wd, req, cap)
    X  = min(max(X, 0), cap);
    n  = size(X, 1);
    lo = -cap * ones(n, 1);
    hi =  cap * ones(n, 1);
    for k = 1:45
        mid  = (lo + hi) / 2;
        S    = sum(min(max(X + mid, 0), cap) .* Wd, 2);
        over = S > req;
        hi(over)  = mid(over);
        lo(~over) = mid(~over);
    end
    lam = (lo + hi) / 2;
    P = min(max(X + lam, 0), cap) .* Wd;
end

%% LOCAL FUNCTION: CHROMOSOME -> FEASIBLE nEV x nHours SCHEDULE
function P = decode_schedule(x, idx, nEV, nHours, Wd, req, cap)
    X = zeros(nEV, nHours);
    X(idx) = x(:);
    P = project_schedule(X, Wd, req, cap);
end

%% LOCAL FUNCTION: GA FITNESS
function score = schedule_fitness(x, idx, nEV, nHours, Wd, req, cap, ...
        baselineEval, Fold, ref, w)
    P = decode_schedule(x, idx, nEV, nHours, Wd, req, cap);
    loadEval = baselineEval + Fold * sum(P, 1)';
    varTerm   = mean((loadEval - mean(loadEval)).^2) / ref.var;
    rangeTerm = ((max(loadEval) - min(loadEval)) / ref.range)^2;
    peakTerm  = (max(0, max(loadEval) - ref.peak) / ref.std)^2;
    score = w.var*varTerm + w.range*rangeTerm + w.peak*peakTerm;
end

%% LOCAL FUNCTION: CONTIGUOUS CHARGING FROM A START HOUR (per EV)
function P = build_contiguous(starts, nEV, nHours, req, arrival, departure, cap)
    P = zeros(nEV, nHours);
    for i = 1:nEV
        remaining = req(i);
        for h = max(round(starts(i)), arrival(i)) : (departure(i) - 1)
            if remaining <= 1e-12 || h >= nHours
                break;
            end
            p = min(cap, remaining);
            P(i, h+1) = p;
            remaining = remaining - p;
        end
    end
end

%% LOCAL FUNCTION: GREEDY / ITERATIVE-BEST-RESPONSE VALLEY FILLING
function P = greedy_valley_fill(baselineEval, Fold, slotToEval, Wd, req, cap, nPasses)
    nEV = size(Wd, 1);
    nHours = size(Wd, 2);
    P = zeros(nEV, nHours);
    Leval = baselineEval(:);
    for pass = 1:nPasses
        for i = 1:nEV
            Leval = Leval - Fold * P(i, :)';
            Lslot = Leval(slotToEval);
            win = find(Wd(i, :) > 0);
            p = waterfill(Lslot(win), req(i), cap);
            P(i, :) = 0;
            P(i, win) = p';
            Leval = Leval + Fold * P(i, :)';
        end
    end
end

%% LOCAL FUNCTION: WATER-FILLING FOR ONE EV
function p = waterfill(L, req, cap)
    L = L(:);
    if req <= 1e-12
        p = zeros(size(L));
        return;
    end
    lo = min(L) - cap;
    hi = max(L) + cap;
    for k = 1:80
        th = (lo + hi) / 2;
        if sum(min(max(th - L, 0), cap)) > req
            hi = th;
        else
            lo = th;
        end
    end
    p = min(max((lo + hi)/2 - L, 0), cap);
end
