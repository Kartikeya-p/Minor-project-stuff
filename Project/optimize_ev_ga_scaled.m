%% EV Fleet Integration Project
% optimize_ev_ga_scaled.m   (NEW FILE: hourly-power GA with a fleet-size multiplier)
%
% Same method as optimize_ev_ga_hourly.m, plus fleetScale: every row of the fleet
% CSV is treated as a group of fleetScale identical EVs (energy x fleetScale,
% charger limit 3.3 kW x fleetScale, uncoordinated schedule x fleetScale).
% 75 records x fleetScale 10 = 750 EVs. The EV share of feeder energy grows, so
% the GA can flatten the feeder load much more (see the study table).
% It also writes uncoordinated_ev_schedule_48h_x<N>.csv for the OpenDSS script.
%
% Vehicle-constrained GA with an HOUR-BY-HOUR charging-power decision
% for every EV (instead of one start hour per EV).
%
% Decision variables : charging power p(i,t), 0 <= p <= capKW, only in
%                      slots arrival(i) <= t < departure(i). One value per
%                      EV per allowed hour (about 1000 variables for 75 EVs).
% Constraints        : handled EXACTLY by a projection ("repair") step that is
%                      applied to every chromosome before it is evaluated:
%                        - 0 <= p <= capKW
%                        - p = 0 outside [arrival, departure)
%                        - sum_t p(i,t)*1h = RequiredEnergy(i)  (each EV)
%                      so every candidate the GA scores is vehicle-feasible.
% Hour convention    : row "Hour = h" is the slot [h, h+1). Power in kW for
%                      one hour = energy in kWh. Same as the previous scripts.
% Objective          : normalised load variance + range + peak-excess penalty.
%                      Evaluated on the ESTIMATED feeder load
%                      (baseline_24h + EV power). It is NOT an OpenDSS result.
%
% objectiveMode:
%   'periodic24' : the same fleet is assumed to repeat every day, so EV power
%                  in hours 24-47 is folded onto hours 0-23 of the baseline.
%                  (Removes the artefact that hours 0-13 of day 1 contain no
%                  EVs and therefore pin the 48 h minimum / range.)
%   'horizon48'  : baseline repeated twice, one fleet-day only (old behaviour).
% Both sets of metrics are always written to the comparison CSV.
%
% Optional benchmark: if quadprog (Optimization Toolbox) is available, the
% exact variance-optimal schedule is computed so you can see how far the GA
% is from the best achievable result.
%
% Requires MATLAB R2016b or newer (implicit expansion) and the Global
% Optimization Toolbox (ga).
%
% Existing result files are NOT overwritten: all outputs carry "_hourly".

clear;
clc;
close all;

%% 1. CONFIGURATION
resultsDir = 'C:\Users\Lenovo\Desktop\Project\result';

fleetFile         = fullfile(resultsDir, 'ev_fleet_energy_validation.csv');
uncoordinatedFile = fullfile(resultsDir, 'uncoordinated_ev_schedule_48h.csv');
baselineFile      = fullfile(resultsDir, 'baseline_24h.csv');

% Optional files (used only if present)
prevGAValidationFile = fullfile(resultsDir, 'GA_vehicle_schedule_validation.csv');
prevGAScheduleFile   = fullfile(resultsDir, 'coordinated_ev_schedule_GA.csv');

fleetScale = 20;                   % real EVs represented by each fleet-CSV record
sfx = sprintf('_x%d', fleetScale);

% Outputs (new names, checkpoints are preserved)
outScheduleFile   = fullfile(resultsDir, ['coordinated_ev_schedule_GA_hourly' sfx '.csv']);
outValidationFile = fullfile(resultsDir, ['GA_hourly_vehicle_validation' sfx '.csv']);
outUncoordScaledFile = fullfile(resultsDir, ['uncoordinated_ev_schedule_48h' sfx '.csv']);
outMatrixFile     = fullfile(resultsDir, ['GA_hourly_vehicle_power_matrix' sfx '.csv']);
outSummaryFile    = fullfile(resultsDir, ['GA_hourly_optimization_summary' sfx '.csv']);
outMetricsFile    = fullfile(resultsDir, ['GA_hourly_metrics_comparison' sfx '.csv']);

nHours    = 48;
nPhases   = 3;
chargerKW = 3.3;                   % per real vehicle
capKW = chargerKW * fleetScale;    % limit of one record (= fleetScale chargers)

objectiveMode = 'periodic24';      % 'periodic24' or 'horizon48'
w.var   = 1.0;                     % weight: normalised variance
w.range = 0.25;                    % weight: normalised range
w.peak  = 10.0;                    % weight: peak above the no-EV peak

populationSize  = 200;
maxGenerations  = 400;
maxStallGen     = 80;
useGreedySeed   = true;            % seed GA with a valley-filling schedule
runQuadprogBenchmark = true;       % exact variance-optimal reference
rngSeed = 42;

tolEnergy = 1e-6;                  % kWh tolerance in the validation

%% 2. LOAD AND CHECK INPUT FILES
requiredFiles = {fleetFile, uncoordinatedFile, baselineFile};
for k = 1:numel(requiredFiles)
    if ~isfile(requiredFiles{k})
        error('Required file not found: %s', requiredFiles{k});
    end
end
if exist('ga', 'file') ~= 2
    error('MATLAB function ga not found. Install the Global Optimization Toolbox.');
end
if nHours ~= 48
    error('This script is written for a 48-hour horizon (nHours = 48).');
end

fleet         = readtable(fleetFile);
uncoordTable  = readtable(uncoordinatedFile);
baselineTable = readtable(baselineFile);

reqFleet = {'EV_ID','ArrivalHour','DepartureHour','InitialEnergy_kWh','TargetEnergy_kWh'};
if ~all(ismember(reqFleet, fleet.Properties.VariableNames))
    error('Fleet CSV must contain: %s', strjoin(reqFleet, ', '));
end
reqSched = {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'};
if ~all(ismember(reqSched, uncoordTable.Properties.VariableNames))
    error('Uncoordinated schedule CSV must contain: %s', strjoin(reqSched, ', '));
end
if ~all(ismember({'Hour','Feeder_kW'}, baselineTable.Properties.VariableNames))
    error('Baseline CSV must contain columns Hour and Feeder_kW.');
end
if isempty(fleet)
    error('The fleet CSV contains no EVs.');
end

% Baseline: sort by hour and require exactly hours 0..23
[bHours, bOrd] = sort(double(baselineTable.Hour(:)));
if ~isequal(bHours', 0:23)
    error('baseline_24h.csv must contain Hour = 0..23 exactly once each.');
end
baseline24 = double(baselineTable.Feeder_kW(bOrd));
baseline24 = baseline24(:);
if any(~isfinite(baseline24)) || any(baseline24 < 0)
    error('Baseline feeder demand contains invalid values.');
end
baseline48 = [baseline24; baseline24];      % modelling assumption: repeat the day

% Uncoordinated aggregate schedule (hours 0..47)
[uHours, uOrd] = sort(double(uncoordTable.Hour(:)));
if ~isequal(uHours', 0:nHours-1)
    error('Uncoordinated schedule must contain Hour = 0..47 exactly once each.');
end
P_uncoord = double([uncoordTable.Phase1_kW(:), uncoordTable.Phase2_kW(:), ...
                    uncoordTable.Phase3_kW(:)]);
P_uncoord = P_uncoord(uOrd, :);
if any(~isfinite(P_uncoord), 'all') || any(P_uncoord < -1e-9, 'all')
    error('Uncoordinated schedule contains invalid or negative values.');
end
P_uncoord(P_uncoord < 0) = 0;
P_uncoord = P_uncoord * fleetScale;      % each record stands for fleetScale EVs

% Fleet data
nEV           = height(fleet);
arrival       = round(double(fleet.ArrivalHour(:)));
departure     = round(double(fleet.DepartureHour(:)));
initialEnergy = double(fleet.InitialEnergy_kWh(:));
targetEnergy  = double(fleet.TargetEnergy_kWh(:));
requiredEnergy = max(0, targetEnergy - initialEnergy) * fleetScale;   % per record (group)

if any(~isfinite([arrival; departure; initialEnergy; targetEnergy]))
    error('Fleet data contain NaN/Inf values.');
end
if any(arrival < 0) || any(departure > nHours) || any(departure <= arrival)
    error('Invalid connection window: need 0 <= arrival < departure <= 48.');
end
winLen = departure - arrival;
if strcmp(objectiveMode, 'periodic24') && any(winLen > 24)
    error(['periodic24 mode needs every connection window <= 24 h (a vehicle ' ...
           'would overlap itself when the day is folded). Use horizon48.']);
end
if any(requiredEnergy > capKW .* winLen + 1e-9)
    bad = find(requiredEnergy > capKW .* winLen + 1e-9);
    error('These EVs cannot get their energy at %.2f kW before departure: %s', ...
        capKW, mat2str(bad'));
end

% Phase assignment
if ismember('Phase', fleet.Properties.VariableNames)
    phase = round(double(fleet.Phase(:)));
    if any(~ismember(phase, 1:nPhases))
        error('Fleet "Phase" column must contain only 1, 2 or 3.');
    end
    fprintf('Phase assignment taken from the fleet CSV "Phase" column.\n');
else
    phase = mod((1:nEV)' - 1, nPhases) + 1;   % round robin (ASSUMPTION)
    fprintf('Phase assignment: round robin (assumption, not read from a file).\n');
end
phaseCounts = accumarray(phase, 1, [nPhases, 1]);
for p = 1:nPhases
    fprintf('Phase %d: %d EVs\n', p, phaseCounts(p));
end

fprintf('\nLoaded %d fleet records x fleetScale %d = %d EVs. Total required energy: %.4f kWh\n', nEV, fleetScale, nEV*fleetScale, sum(requiredEnergy));
fprintf('Total baseline energy per day: %.1f kWh (EV share %.3f %%)\n', ...
    sum(baseline24), 100*sum(requiredEnergy)/sum(baseline24));

%% 3. EVALUATION SET-UP
slots = 0:nHours-1;
Wlog  = slots >= arrival & slots < departure;   % nEV x nHours connection mask
Wd    = double(Wlog);
idx   = find(Wlog);                             % chromosome <-> matrix mapping
[evIdx, slotIdx] = find(Wlog);                  % same (column-major) order as idx
nVar  = numel(idx);

switch objectiveMode
    case 'periodic24'
        Fold = [eye(24), eye(24)];              % 24 x 48
        baselineEval = baseline24;
        slotToEval = mod(slots, 24)' + 1;
    case 'horizon48'
        Fold = eye(nHours);
        baselineEval = baseline48;
        slotToEval = (1:nHours)';
    otherwise
        error('objectiveMode must be ''periodic24'' or ''horizon48''.');
end

ref.var   = max(mean((baselineEval - mean(baselineEval)).^2), eps);
ref.std   = sqrt(ref.var);
ref.range = max(max(baselineEval) - min(baselineEval), eps);
ref.peak  = max(baselineEval);

fprintf('\nObjective mode: %s | decision variables: %d\n', objectiveMode, nVar);

fitness = @(x) schedule_fitness(x, idx, nEV, nHours, Wd, requiredEnergy, ...
    capKW, baselineEval, Fold, ref, w);

%% 4. SEED SCHEDULES
rng(rngSeed, 'twister');
seedNames = {};
seedMats  = {};

% (a) earliest-start charging (an uncoordinated-like per-EV schedule)
P_early = build_contiguous(arrival, nEV, nHours, requiredEnergy, arrival, departure, capKW);
seedNames{end+1} = 'EarliestStart';  seedMats{end+1} = P_early;

% (b) previous start-time GA, if the validation file allows rebuilding it
P_prevStart = [];
if isfile(prevGAValidationFile)
    prev = readtable(prevGAValidationFile);
    if all(ismember({'EV_ID','GAStartHour'}, prev.Properties.VariableNames))
        [tf, loc] = ismember(fleet.EV_ID, prev.EV_ID);
        if all(tf)
            st = double(prev.GAStartHour(loc));
            P_prevStart = build_contiguous(st, nEV, nHours, requiredEnergy, ...
                arrival, departure, capKW);
            seedNames{end+1} = 'PreviousStartTimeGA';  seedMats{end+1} = P_prevStart;
        end
    end
end

% (c) greedy valley filling (iterative best response; near-optimal for variance)
P_greedy = greedy_valley_fill(baselineEval, Fold, slotToEval, Wd, requiredEnergy, ...
    capKW, 8);
if useGreedySeed
    seedNames{end+1} = 'GreedyValleyFill';  seedMats{end+1} = P_greedy;
end

nSeeds = numel(seedMats);
initPop = zeros(populationSize, nVar);
for s = 1:nSeeds
    initPop(s, :) = seedMats{s}(idx)';
end
nPerturbed = round(0.3 * populationSize);
for r = nSeeds+1 : min(populationSize, nSeeds + nPerturbed)
    base = seedMats{randi(nSeeds)}(idx)';
    initPop(r, :) = min(max(base + 0.25*capKW*randn(1, nVar), 0), capKW);
end
for r = nSeeds + nPerturbed + 1 : populationSize
    initPop(r, :) = capKW * rand(1, nVar);
end

initScores = zeros(populationSize, 1);
for r = 1:populationSize
    initScores(r) = fitness(initPop(r, :));
end
[bestInitScore, bestInitRow] = min(initScores);
fprintf('Best initial-population fitness: %.8f (row %d)\n', bestInitScore, bestInitRow);

%% 5. RUN THE GA
lb = zeros(nVar, 1);
ub = capKW * ones(nVar, 1);

options = optimoptions('ga', ...
    'Display', 'iter', ...
    'PopulationSize', populationSize, ...
    'MaxGenerations', maxGenerations, ...
    'MaxStallGenerations', maxStallGen, ...
    'FunctionTolerance', 1e-10, ...
    'InitialPopulationMatrix', initPop, ...
    'EliteCount', max(2, round(0.05*populationSize)), ...
    'CrossoverFraction', 0.8, ...
    'UseVectorized', false);

fprintf('\nStarting hourly-power GA...\n');
[xBest, fBest, exitflag, output] = ga(fitness, nVar, [], [], [], [], lb, ub, [], options);

if isempty(xBest) || numel(xBest) ~= nVar || any(~isfinite(xBest))
    error('GA did not return a valid solution.');
end
fprintf('\nGA finished. Exit flag: %d | best fitness: %.8f | initial best: %.8f\n', ...
    exitflag, fBest, bestInitScore);
if isfield(output, 'message')
    fprintf('%s\n', output.message);
end

P_ga = decode_schedule(xBest, idx, nEV, nHours, Wd, requiredEnergy, capKW);

%% 6. OPTIONAL: EXACT VARIANCE-OPTIMAL BENCHMARK (quadprog)
P_qp = [];
if runQuadprogBenchmark && exist('quadprog', 'file') == 2
    try
        A   = Fold(:, slotIdx);                           % nEval x nVar
        Aeq = sparse(evIdx, (1:nVar)', 1, nEV, nVar);
        m   = (sum(baselineEval) + sum(requiredEnergy)) / size(Fold, 1);
        H   = 2 * (A' * A);
        f   = 2 * (A' * (baselineEval - m));
        qpOpts = optimoptions('quadprog', 'Display', 'off');
        xQP = quadprog(H, f, [], [], Aeq, requiredEnergy, lb, ub, [], qpOpts);
        if ~isempty(xQP)
            P_qp = decode_schedule(xQP', idx, nEV, nHours, Wd, requiredEnergy, capKW);
            fprintf('quadprog benchmark computed.\n');
        end
    catch ME
        warning('quadprog benchmark failed and was skipped: %s', ME.message);
    end
else
    fprintf('quadprog benchmark skipped (disabled or Optimization Toolbox missing).\n');
end

%% 7. VALIDATE THE GA SCHEDULE (vehicle by vehicle)
energyDelivered = sum(P_ga, 2);
unmetEnergy     = max(0, requiredEnergy - energyDelivered);
energyOutside   = sum(P_ga .* (1 - Wd), 2);
maxPowerEV      = max(P_ga, [], 2);
nChargeHours    = sum(P_ga > 1e-6, 2);

firstHour = nan(nEV, 1);
lastHour  = nan(nEV, 1);
for i = 1:nEV
    on = find(P_ga(i, :) > 1e-6);
    if ~isempty(on)
        firstHour(i) = on(1) - 1;
        lastHour(i)  = on(end) - 1;
    end
end

feasible = abs(energyDelivered - requiredEnergy) <= tolEnergy & ...
           maxPowerEV <= capKW + 1e-9 & energyOutside <= 1e-9 & ...
           all(P_ga >= -1e-12, 2);

Pphase = zeros(nHours, nPhases);
for p = 1:nPhases
    Pphase(:, p) = sum(P_ga(phase == p, :), 1)';
end
phaseLimit = phaseCounts(:)' * capKW;
phaseOK = all(Pphase <= phaseLimit + 1e-6, 'all');

fprintf('\nVEHICLE-LEVEL VALIDATION (estimated schedule)\n');
fprintf('EVs feasible:                %d / %d\n', sum(feasible), nEV);
fprintf('Required energy:             %.6f kWh\n', sum(requiredEnergy));
fprintf('Delivered energy:            %.6f kWh\n', sum(energyDelivered));
fprintf('Max unmet energy (any EV):   %.3e kWh\n', max(unmetEnergy));
fprintf('Max energy outside window:   %.3e kWh\n', max(energyOutside));
fprintf('Max per-EV power:            %.4f kW (limit %.2f)\n', max(maxPowerEV), capKW);
fprintf('Phase aggregate limits met:  %d\n', phaseOK);
if ~all(feasible) || ~phaseOK
    error('Optimised schedule violates a vehicle or phase constraint. Not saving.');
end

%% 8. METRICS FOR ALL CASES (both evaluation modes)
uncoordTotal = sum(P_uncoord, 2);
gaTotal      = sum(P_ga, 1)';       % nHours x 1 (sum over EVs)

caseNames = {'Baseline_noEV'; 'Uncoordinated'; 'GA_hourly'; 'GreedyValleyFill'};
caseEV    = {zeros(nHours,1), uncoordTotal, gaTotal, sum(P_greedy,1)'};
if ~isempty(P_qp)
    caseNames{end+1,1} = 'QP_variance_optimum';  caseEV{end+1} = sum(P_qp,1)';
end
if isfile(prevGAScheduleFile)
    pg = readtable(prevGAScheduleFile);
    if all(ismember(reqSched, pg.Properties.VariableNames)) && height(pg) == nHours
        [~, pgOrd] = sort(double(pg.Hour(:)));
        pgTot = fleetScale * sum(double([pg.Phase1_kW(:), pg.Phase2_kW(:), pg.Phase3_kW(:)]), 2);
        caseNames{end+1,1} = 'PreviousStartTimeGA';  caseEV{end+1} = pgTot(pgOrd);
    end
end

nCases = numel(caseNames);
M = zeros(nCases, 8);   % peak48 range48 std48 peak24 range24 std24 energy maxEV
for c = 1:nCases
    ev = caseEV{c}(:);
    L48 = baseline48 + ev;
    L24 = baseline24 + ev(1:24) + ev(25:48);
    M(c,:) = [max(L48), max(L48)-min(L48), std(L48), ...
              max(L24), max(L24)-min(L24), std(L24), sum(ev), max(ev)];
end
metricsTable = table(caseNames, M(:,1), M(:,2), M(:,3), M(:,4), M(:,5), M(:,6), M(:,7), M(:,8), ...
    'VariableNames', {'Case','Peak48h_kW','Range48h_kW','Std48h_kW', ...
    'PeakPeriodic24h_kW','RangePeriodic24h_kW','StdPeriodic24h_kW', ...
    'TotalEVEnergy_kWh','MaxAggregateEV_kW'});
disp(metricsTable);
writetable(metricsTable, outMetricsFile);

iU = find(strcmp(caseNames, 'Uncoordinated'));
iG = find(strcmp(caseNames, 'GA_hourly'));
if strcmp(objectiveMode, 'periodic24')
    cols = [4 5 6];
else
    cols = [1 2 3];
end
peakU = M(iU, cols(1));  rangeU = M(iU, cols(2));  stdU = M(iU, cols(3));
peakG = M(iG, cols(1));  rangeG = M(iG, cols(2));  stdG = M(iG, cols(3));
peakRed  = 100 * (peakU  - peakG ) / max(abs(peakU),  eps);
rangeRed = 100 * (rangeU - rangeG) / max(abs(rangeU), eps);
iB = find(strcmp(caseNames, 'Baseline_noEV'));

fprintf('\nESTIMATED (not OpenDSS) comparison, mode = %s\n', objectiveMode);
fprintf('Peak  : uncoordinated %.3f kW | GA %.3f kW | change %.4f %%\n', peakU, peakG, peakRed);
fprintf('Range : uncoordinated %.3f kW | GA %.3f kW | change %.4f %%\n', rangeU, rangeG, rangeRed);
fprintf('Std   : uncoordinated %.3f kW | GA %.3f kW | no-EV baseline %.3f kW\n', ...
    stdU, stdG, M(iB, cols(3)));
fprintf('Peak with no EVs = %.3f kW: the GA peak cannot go below this.\n', M(iB, cols(1)));

%% 9. SAVE OUTPUTS
hourCol = (0:nHours-1)';
coordinatedTable = table(hourCol, Pphase(:,1), Pphase(:,2), Pphase(:,3), ...
    'VariableNames', {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'});
writetable(coordinatedTable, outScheduleFile);
writetable(table(hourCol, P_uncoord(:,1), P_uncoord(:,2), P_uncoord(:,3), ...
    'VariableNames', {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'}), outUncoordScaledFile);

vehicleResults = table(fleet.EV_ID(:), arrival, departure, phase, requiredEnergy, ...
    energyDelivered, unmetEnergy, maxPowerEV, energyOutside, nChargeHours, ...
    firstHour, lastHour, feasible, fleetScale*ones(nEV,1), ...
    'VariableNames', {'EV_ID','ArrivalHour','DepartureHour','Phase', ...
    'RequiredEnergy_kWh','EnergyDelivered_kWh','UnmetEnergy_kWh', ...
    'MaxPower_kW','EnergyOutsideWindow_kWh','NumChargingHours', ...
    'FirstChargeHour','LastChargeHour','Feasible','VehiclesRepresented'});
writetable(vehicleResults, outValidationFile);

hNames = arrayfun(@(h) sprintf('H%02d', h), 0:nHours-1, 'UniformOutput', false);
matrixTable = [table(fleet.EV_ID(:), phase, 'VariableNames', {'EV_ID','Phase'}), ...
               array2table(P_ga, 'VariableNames', hNames)];
writetable(matrixTable, outMatrixFile);

summaryTable = table(peakU, peakG, peakRed, rangeU, rangeG, rangeRed, stdU, stdG, ...
    fBest, exitflag, sum(requiredEnergy), sum(energyDelivered), sum(unmetEnergy), ...
    M(iB, cols(1)), M(iB, cols(3)), bestInitScore, string(objectiveMode), ...
    'VariableNames', {'PeakUncoordinated_kW','PeakGA_Estimated_kW', ...
    'PeakReductionPercent','RangeUncoordinated_kW','RangeGA_kW', ...
    'RangeReductionPercent','StdUncoordinated_kW','StdGA_kW','Fitness', ...
    'ExitFlag','RequiredEnergy_kWh','DeliveredEnergy_kWh','UnmetEnergy_kWh', ...
    'PeakNoEV_kW','StdNoEV_kW','InitialBestFitness','ObjectiveMode'});
writetable(summaryTable, outSummaryFile);

%% 10. PLOTS
fig1 = figure('Name', 'Aggregate EV charging power', 'Color', 'w');
plot(hourCol, uncoordTotal, 'o-', 'LineWidth', 1.3); hold on;
plot(hourCol, gaTotal, 's-', 'LineWidth', 1.3);
leg = {'Uncoordinated', 'GA hourly'};
if ~isempty(P_qp)
    plot(hourCol, sum(P_qp,1)', '--', 'LineWidth', 1.2);  leg{end+1} = 'QP variance optimum';
end
xlabel('Hour of simulation'); ylabel('Aggregate EV charging power (kW)');
title('Aggregate EV Charging Power'); legend(leg, 'Location', 'best'); grid on;
xlim([0 nHours-1]);
saveas(fig1, fullfile(resultsDir, ['GA_hourly_EV_schedule_comparison' sfx '.png']));

fig2 = figure('Name', 'Estimated feeder demand', 'Color', 'w');
plot(hourCol, baseline48, 'k-', 'LineWidth', 1.0); hold on;
plot(hourCol, baseline48 + uncoordTotal, 'o-', 'LineWidth', 1.2);
plot(hourCol, baseline48 + gaTotal, 's-', 'LineWidth', 1.2);
xlabel('Hour of simulation'); ylabel('Estimated feeder demand (kW)');
title('ESTIMATED Feeder Demand (baseline repeated for 48 h; not OpenDSS)');
legend('Baseline (no EVs)', 'Uncoordinated', 'GA hourly', 'Location', 'best');
grid on; xlim([0 nHours-1]);
saveas(fig2, fullfile(resultsDir, ['GA_hourly_load_comparison' sfx '.png']));

fig3 = figure('Name', 'GA EV power by phase', 'Color', 'w');
plot(hourCol, Pphase(:,1), 'o-', hourCol, Pphase(:,2), 's-', hourCol, Pphase(:,3), '^-', 'LineWidth', 1.2);
xlabel('Hour of simulation'); ylabel('EV charging power (kW)');
title('GA Hourly Schedule by Phase'); legend('Phase 1','Phase 2','Phase 3','Location','best');
grid on; xlim([0 nHours-1]);
saveas(fig3, fullfile(resultsDir, ['GA_hourly_phase_power' sfx '.png']));

%% 11. COMPLETION
fprintf('\n============================================\n');
fprintf('HOURLY-POWER GA FINISHED (estimated results)\n');
fprintf('============================================\n');
fprintf('Schedule : %s\n', outScheduleFile);
fprintf('Uncoord  : %s  (scaled copy for OpenDSS)\n', outUncoordScaledFile);
fprintf('Validation: %s\n', outValidationFile);
fprintf('Metrics  : %s\n', outMetricsFile);
fprintf(['\nNext: run_opendss_three_cases_scaled.m applies this schedule in OpenDSS. ' ...
         'Do not quote improvements before those results are checked.\n']);

%% LOCAL FUNCTION: PROJECT A SCHEDULE ONTO THE FEASIBLE SET
% Euclidean projection of every row onto
%   {p : 0 <= p <= cap on the connection window, 0 elsewhere, sum(p) = req}.
% p = clip(X + lambda_i, 0, cap) with lambda_i found by bisection.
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
% Each EV in turn re-optimises its own schedule against the load created by
% the baseline and all other EVs (water-filling). Repeating this converges
% towards the variance-optimal schedule of this convex problem.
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
