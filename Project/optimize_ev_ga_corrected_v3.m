%% EV Fleet Integration Project
% Vehicle-constrained Genetic Algorithm for the IEEE 13-bus feeder
% Full corrected version of optimize_ev_ga.m
%
% Decision variable:
%   One integer charging start hour per EV.
%
% Assumptions:
%   - Each EV charges continuously from its chosen start time until its
%     required energy has been delivered, with a partial final hour allowed.
%   - EV charging power is limited to chargerKW.
%   - EVs charge only between arrival and departure.
%   - The 24-hour OpenDSS baseline is repeated to form a 48-hour profile.
%   - This GA uses a simplified feeder-load objective. Final electrical
%     results must be validated by running the schedule through OpenDSS.

clear;
clc;
close all;

%% 1. CONFIGURATION
resultsDir = 'C:\Users\Lenovo\Desktop\Project\result';

fleetFile = fullfile(resultsDir, 'ev_fleet_energy_validation.csv');
uncoordinatedFile = fullfile(resultsDir, 'uncoordinated_ev_schedule_48h.csv');
baselineFile = fullfile(resultsDir, 'baseline_24h.csv');

nHours = 48;
nPhases = 3;
chargerKW = 3.3;

if ~isfolder(resultsDir)
    error('Results folder not found: %s', resultsDir);
end
if ~isfile(fleetFile)
    error('Fleet CSV not found: %s', fleetFile);
end
if ~isfile(uncoordinatedFile)
    error('Uncoordinated schedule CSV not found: %s', uncoordinatedFile);
end
if ~isfile(baselineFile)
    error('Baseline CSV not found: %s', baselineFile);
end

%% 2. LOAD INPUT DATA
fleet = readtable(fleetFile);
uncoordTable = readtable(uncoordinatedFile);
baselineTable = readtable(baselineFile);

requiredFleetColumns = {'EV_ID','ArrivalHour','DepartureHour', ...
    'InitialEnergy_kWh','TargetEnergy_kWh'};
if ~all(ismember(requiredFleetColumns, fleet.Properties.VariableNames))
    error(['Fleet CSV must contain: EV_ID, ArrivalHour, DepartureHour, ' ...
        'InitialEnergy_kWh, TargetEnergy_kWh.']);
end

requiredScheduleColumns = {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'};
if ~all(ismember(requiredScheduleColumns, uncoordTable.Properties.VariableNames))
    error(['Uncoordinated schedule CSV must contain: Hour, Phase1_kW, ' ...
        'Phase2_kW, Phase3_kW.']);
end

requiredBaselineColumns = {'Hour','Feeder_kW'};
if ~all(ismember(requiredBaselineColumns, baselineTable.Properties.VariableNames))
    error('Baseline CSV must contain columns named Hour and Feeder_kW.');
end

if height(baselineTable) ~= 24
    error('baseline_24h.csv must contain exactly 24 hourly rows.');
end
if height(uncoordTable) ~= nHours
    error('The uncoordinated schedule must contain exactly %d rows.', nHours);
end
if isempty(fleet)
    error('The EV fleet CSV contains no EV records.');
end

baselineHours = double(baselineTable.Hour(:));
baseline24 = double(baselineTable.Feeder_kW(:));
if any(~isfinite(baseline24)) || any(baseline24 < 0)
    error('Baseline feeder demand contains invalid or negative values.');
end
if numel(unique(baselineHours)) ~= 24
    warning('Baseline Hour values are not unique; rows will be used in file order.');
end

% Explicit modelling assumption: repeat the measured daily profile.
baselineLoad = repmat(baseline24, 2, 1);

arrival = round(double(fleet.ArrivalHour(:)));
departure = round(double(fleet.DepartureHour(:)));
initialEnergy = double(fleet.InitialEnergy_kWh(:));
targetEnergy = double(fleet.TargetEnergy_kWh(:));
requiredEnergy = max(0, targetEnergy - initialEnergy);

P_uncoord = double([uncoordTable.Phase1_kW(:), ...
    uncoordTable.Phase2_kW(:), uncoordTable.Phase3_kW(:)]);

if any(~isfinite(P_uncoord), 'all') || any(P_uncoord < -1e-9, 'all')
    error('Uncoordinated schedule contains invalid or negative power values.');
end
P_uncoord(P_uncoord < 0) = 0;

nEV = height(fleet);
hour = (0:nHours-1)';

fprintf('Loaded %d EVs.\n', nEV);
fprintf('Horizon: %d hours; charger rating: %.2f kW per EV.\n', nHours, chargerKW);
fprintf('Total required charging energy: %.4f kWh\n', sum(requiredEnergy));

%% 3. VALIDATE CONNECTION WINDOWS AND ENERGY
if any(~isfinite(arrival)) || any(~isfinite(departure)) || ...
        any(arrival < 0) || any(departure > nHours) || any(departure <= arrival)
    error(['Invalid EV connection window. Arrival must be >= 0, departure ' ...
        'must be <= 48, and departure must be later than arrival.']);
end
if any(~isfinite(initialEnergy)) || any(~isfinite(targetEnergy)) || ...
        any(~isfinite(requiredEnergy)) || any(requiredEnergy < 0)
    error('EV energy data contain invalid values.');
end

% A vehicle may charge in slots arrival, arrival+1, ..., departure-1.
% The final slot can be a partial-power slot.
zeroEnergy = requiredEnergy < 1e-8;
chargeSlots = ceil(requiredEnergy / chargerKW - 1e-10);
chargeSlots(zeroEnergy) = 0;

earliestStart = arrival;
latestStart = departure - chargeSlots;
latestStart(zeroEnergy) = departure(zeroEnergy) - 1;

bad = latestStart < earliestStart & ~zeroEnergy;
if any(bad)
    badIDs = string(fleet.EV_ID(bad));
    error('EVs cannot receive required energy before departure: %s', ...
        strjoin(badIDs, ', '));
end

%% 4. ASSIGN PHASES
% Round-robin assignment. If your feeder connection uses a different phase
% assignment, replace this with the actual phase mapping.
phase = mod((1:nEV)' - 1, nPhases) + 1;
phaseCounts = accumarray(phase, 1, [nPhases, 1]);

fprintf('\nEVs assigned to each phase:\n');
for p = 1:nPhases
    fprintf('Phase %d: %d EVs\n', p, phaseCounts(p));
end

%% 5. BUILD A FEASIBLE INITIAL POPULATION
lowerBound = double(earliestStart(:));
upperBound = double(latestStart(:));
intcon = 1:nEV;

rng(42, 'twister'); % Reproducible GA runs
populationSize = 120;
maxGenerations = 200;
initialPopulation = zeros(populationSize, nEV);
initialPopulation(1,:) = lowerBound';

% Include the earliest-start schedule and random feasible schedules.
for r = 2:populationSize
    initialPopulation(r,:) = (lowerBound + ...
        rand(nEV,1).*(upperBound-lowerBound))';
    initialPopulation(r,:) = round(initialPopulation(r,:));
end

%% 6. DEFINE THE OBJECTIVE
% The objective minimizes normalized load variance and range, and penalizes
% any new peak above the baseline peak. This avoids the old max(load)^2 term,
% which was large and nearly constant and could dominate the objective.
% This remains a simplified feeder-load objective, not an OpenDSS power-flow objective.
fitness = @(x) vehicle_schedule_fitness( ...
    x, nEV, nHours, nPhases, phase, requiredEnergy, ...
    arrival, departure, chargerKW, baselineLoad);

if exist('ga', 'file') ~= 2
    error('MATLAB function ga was not found. Install/enable Global Optimization Toolbox.');
end

options = optimoptions('ga', ...
    'Display', 'iter', ...
    'PopulationSize', populationSize, ...
    'MaxGenerations', maxGenerations, ...
    'FunctionTolerance', 1e-6, ...
    'InitialPopulationMatrix', initialPopulation, ...
    'UseVectorized', false, ...
    'EliteCount', max(2, round(0.05*populationSize)));

%% 7. RUN GENETIC ALGORITHM
fprintf('\nStarting vehicle-constrained GA optimization...\n');
[xBest, fBest, exitflag, output] = ga( ...
    fitness, nEV, [], [], [], [], ...
    lowerBound, upperBound, [], intcon, options);

if isempty(xBest) || numel(xBest) ~= nEV || any(~isfinite(xBest))
    error('GA did not return a valid solution.');
end

xBest = round(xBest(:));
if any(xBest < lowerBound) || any(xBest > upperBound)
    error('GA solution violates a vehicle start-hour bound.');
end

fprintf('\nGA finished. Exit flag: %d\n', exitflag);
fprintf('Best objective value: %.8f\n', fBest);
if isfield(output, 'message')
    fprintf('%s\n', output.message);
end

%% 8. RECONSTRUCT AND VALIDATE THE SCHEDULE
[P_ga, energyDelivered, unmetEnergy] = build_vehicle_schedule( ...
    xBest, nEV, nHours, nPhases, phase, requiredEnergy, ...
    arrival, departure, chargerKW);

if any(unmetEnergy > 1e-6)
    error('Optimized schedule leaves unmet energy for one or more EVs.');
end
if any(P_ga < -1e-9, 'all') || any(~isfinite(P_ga), 'all')
    error('Optimized schedule contains invalid power values.');
end

% Check each EV receives the required energy and remains within its window.
for i = 1:nEV
    if energyDelivered(i) + 1e-6 < requiredEnergy(i)
        error('EV %s did not receive its required energy.', string(fleet.EV_ID(i)));
    end
end

fprintf('\nENERGY VALIDATION\n');
fprintf('Required energy:  %.6f kWh\n', sum(requiredEnergy));
fprintf('Delivered energy: %.6f kWh\n', sum(energyDelivered));
fprintf('Unmet energy:     %.8f kWh\n', sum(unmetEnergy));

%% 9. COMPARE LOAD PROFILES
uncoordTotal = sum(P_uncoord, 2);
gaTotal = sum(P_ga, 2);

loadUncoord = baselineLoad + uncoordTotal;
loadGA = baselineLoad + gaTotal;

peakUncoord = max(loadUncoord);
peakGA = max(loadGA);
rangeUncoord = max(loadUncoord) - min(loadUncoord);
rangeGA = max(loadGA) - min(loadGA);
stdUncoord = std(loadUncoord);
stdGA = std(loadGA);

peakReductionPercent = 100 * (peakUncoord - peakGA) / max(abs(peakUncoord), eps);
rangeReductionPercent = 100 * (rangeUncoord - rangeGA) / max(abs(rangeUncoord), eps);

fprintf('\nESTIMATED LOAD PROFILE COMPARISON\n');
fprintf('Uncoordinated peak: %.4f kW\n', peakUncoord);
fprintf('GA-coordinated peak: %.4f kW\n', peakGA);
fprintf('Peak reduction: %.4f %%\n', peakReductionPercent);
fprintf('Uncoordinated load range: %.4f kW\n', rangeUncoord);
fprintf('GA-coordinated load range: %.4f kW\n', rangeGA);
fprintf('Range reduction: %.4f %%\n', rangeReductionPercent);
fprintf('Uncoordinated load standard deviation: %.4f kW\n', stdUncoord);
fprintf('GA load standard deviation: %.4f kW\n', stdGA);

%% 10. SAVE COORDINATED PHASE SCHEDULE
coordinatedTable = table(hour, P_ga(:,1), P_ga(:,2), P_ga(:,3), ...
    'VariableNames', {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'});
writetable(coordinatedTable, fullfile(resultsDir, 'coordinated_ev_schedule_GA.csv'));

%% 11. SAVE INDIVIDUAL VEHICLE VALIDATION
vehicleResults = table( ...
    fleet.EV_ID(:), arrival, departure, phase, requiredEnergy, ...
    xBest, energyDelivered, unmetEnergy, ...
    'VariableNames', {'EV_ID','ArrivalHour','DepartureHour','Phase', ...
    'RequiredEnergy_kWh','GAStartHour','EnergyDelivered_kWh','UnmetEnergy_kWh'});
writetable(vehicleResults, fullfile(resultsDir, 'GA_vehicle_schedule_validation.csv'));

%% 12. SAVE SUMMARY
summaryTable = table( ...
    peakUncoord, peakGA, peakReductionPercent, ...
    rangeUncoord, rangeGA, rangeReductionPercent, ...
    stdUncoord, stdGA, fBest, exitflag, ...
    sum(requiredEnergy), sum(energyDelivered), sum(unmetEnergy), ...
    'VariableNames', {'PeakUncoordinated_kW','PeakGA_Estimated_kW', ...
    'PeakReductionPercent','RangeUncoordinated_kW','RangeGA_kW', ...
    'RangeReductionPercent','StdUncoordinated_kW','StdGA_kW', ...
    'Fitness','ExitFlag','RequiredEnergy_kWh','DeliveredEnergy_kWh','UnmetEnergy_kWh'});
writetable(summaryTable, fullfile(resultsDir, 'GA_optimization_summary.csv'));

%% 13. PLOT EV CHARGING COMPARISON
fig1 = figure('Name', 'EV Charging Schedule Comparison', 'Color', 'w');
plot(hour, uncoordTotal, 'o-', 'LineWidth', 1.3);
hold on;
plot(hour, gaTotal, 's-', 'LineWidth', 1.3);
xlabel('Hour of simulation');
ylabel('Aggregate EV charging power (kW)');
title('Uncoordinated vs GA-Coordinated EV Charging');
legend('Uncoordinated', 'GA coordinated', 'Location', 'best');
grid on;
xlim([0 nHours-1]);
saveas(fig1, fullfile(resultsDir, 'GA_EV_schedule_comparison.png'));

%% 14. PLOT ESTIMATED FEEDER DEMAND
fig2 = figure('Name', 'Estimated Feeder Demand Comparison', 'Color', 'w');
plot(hour, loadUncoord, 'o-', 'LineWidth', 1.3);
hold on;
plot(hour, loadGA, 's-', 'LineWidth', 1.3);
xlabel('Hour of simulation');
ylabel('Estimated feeder demand (kW)');
title('Estimated Feeder Demand: Uncoordinated vs GA');
legend('Uncoordinated', 'GA coordinated', 'Location', 'best');
grid on;
xlim([0 nHours-1]);
saveas(fig2, fullfile(resultsDir, 'GA_load_comparison.png'));

%% 15. PLOT DAILY BASELINE USED BY THE OPTIMIZER
fig3 = figure('Name', 'Baseline Profile Used', 'Color', 'w');
plot(hour, baselineLoad, 'o-', 'LineWidth', 1.2);
xlabel('Hour of simulation');
ylabel('Baseline feeder demand (kW)');
title('Baseline Feeder Profile Used by GA (24-hour profile repeated)');
grid on;
xlim([0 nHours-1]);
saveas(fig3, fullfile(resultsDir, 'GA_baseline_profile_used.png'));

%% 16. COMPLETION SUMMARY
fprintf('\n============================================\n');
fprintf('VEHICLE-CONSTRAINED GA FINISHED\n');
fprintf('============================================\n');
fprintf('Coordinated schedule: %s\n', fullfile(resultsDir, 'coordinated_ev_schedule_GA.csv'));
fprintf('Vehicle validation:   %s\n', fullfile(resultsDir, 'GA_vehicle_schedule_validation.csv'));
fprintf('Summary:              %s\n', fullfile(resultsDir, 'GA_optimization_summary.csv'));
fprintf(['\nIMPORTANT: The GA optimizes an estimated feeder-load profile. ' ...
    'Run coordinated_ev_schedule_GA.csv through OpenDSS and compare actual ' ...
    'OpenDSS feeder power and phase voltages before reporting final results.\n']);

%% LOCAL FUNCTION: BUILD CONTIGUOUS CHARGING SESSIONS
function [P, delivered, unmet] = build_vehicle_schedule( ...
    starts, nEV, nHours, nPhases, phase, requiredEnergy, ...
    arrival, departure, chargerKW)

    P = zeros(nHours, nPhases);
    delivered = zeros(nEV, 1);
    unmet = zeros(nEV, 1);

    for i = 1:nEV
        remaining = requiredEnergy(i);
        startHour = round(starts(i));

        if remaining <= 1e-8
            continue;
        end

        % Schedule charging from startHour until required energy is met.
        for h = startHour:(departure(i)-1)
            if h < arrival(i) || h >= nHours || remaining <= 1e-8
                continue;
            end

            p = min(chargerKW, remaining); % partial final hour permitted
            P(h+1, phase(i)) = P(h+1, phase(i)) + p;
            delivered(i) = delivered(i) + p; % one-hour slot, kW == kWh
            remaining = max(0, remaining - p);
        end

        unmet(i) = remaining;
    end
end

%% LOCAL FUNCTION: FITNESS
function score = vehicle_schedule_fitness( ...
    x, nEV, nHours, nPhases, phase, requiredEnergy, ...
    arrival, departure, chargerKW, baselineLoad)

    [P, ~, unmet] = build_vehicle_schedule( ...
        round(x(:)), nEV, nHours, nPhases, phase, ...
        requiredEnergy, arrival, departure, chargerKW);

    totalLoad = baselineLoad(:) + sum(P, 2);
    baselineLoad = baselineLoad(:);

    % Scale objective terms by the baseline mean so the score is dimensionless.
    scale = max(mean(baselineLoad), 1);
    loadMean = mean(totalLoad);
    varianceTerm = mean((totalLoad - loadMean).^2) / scale^2;
    rangeTerm = ((max(totalLoad) - min(totalLoad)) / scale)^2;

    % Only penalize a peak if EV charging pushes demand above the no-EV peak.
    peakExcess = max(0, max(totalLoad) - max(baselineLoad));
    peakTerm = (peakExcess / scale)^2;

    % A very large penalty keeps any infeasible schedule from being preferred.
    unmetPenalty = 1e6 * sum(unmet.^2) / scale^2;

    % Range and variance flatten the load; peak term discourages new maxima.
    score = varianceTerm + 2.0 * rangeTerm + 10.0 * peakTerm + unmetPenalty;
end
