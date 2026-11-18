
%% EV Fleet Integration Project
% Vehicle-Constrained Genetic Algorithm
% IEEE 13-Bus Feeder - Coordinated EV Charging
%
% Uses the existing 75-EV fleet validation CSV.
% Each GA variable represents one EV's charging start hour.
%
% Constraints:
% 1. Charging occurs only while the EV is connected.
% 2. Each EV charges at no more than 3.3 kW.
% 3. Each EV receives its required energy before departure.
% 4. Charging energy is preserved for every EV.
%
% IMPORTANT:
% This script optimizes a simplified feeder-load objective.
% OpenDSS validation is a separate subsequent step.

clear;
clc;
close all;

%% 1. CONFIGURATION

resultsDir = ...
    'C:\Users\Lenovo\Desktop\Project\result';

fleetFile = fullfile(resultsDir, ...
    'ev_fleet_energy_validation.csv');

uncoordinatedFile = fullfile(resultsDir, ...
    'uncoordinated_ev_schedule_48h.csv');

baselineFile = fullfile(resultsDir, 'baseline_24h.csv');

nHours = 48;
nPhases = 3;
chargerKW = 3.3;

if ~isfolder(resultsDir)
    error('Results folder not found: %s',resultsDir);
end

if ~isfile(fleetFile)
    error(['Fleet CSV not found: %s\n' ...
        'Copy your uploaded fleet validation CSV into the results folder ' ...
        'and name it ev_fleet_energy_validation.csv.'],fleetFile);
end

if ~isfile(uncoordinatedFile)
    error('Uncoordinated schedule CSV not found: %s', ...
        uncoordinatedFile);
end

if ~isfile(baselineFile)
    error(['Baseline CSV not found: %s\n' ...
        'Export the 24-hour OpenDSS baseline as baseline_24h.csv.'], ...
        baselineFile);
end

%% 2. LOAD THE EV FLEET AND FEEDER PROFILES

fleet = readtable(fleetFile);
uncoordTable = readtable(uncoordinatedFile);
baselineTable = readtable(baselineFile);

requiredBaselineColumns = {'Hour','Feeder_kW'};
if ~all(ismember(requiredBaselineColumns, ...
        baselineTable.Properties.VariableNames))
    error('Baseline CSV must contain Hour and Feeder_kW columns.');
end

if height(baselineTable) ~= 24
    error('Expected baseline_24h.csv to contain exactly 24 hourly rows.');
end

% Use the measured OpenDSS baseline for hours 0-23 and repeat it
% for hours 24-47. This avoids the previous fixed-baseline approximation.
baseline24 = baselineTable.Feeder_kW(:);
if any(~isfinite(baseline24)) || any(baseline24 < 0)
    error('Baseline feeder demand contains invalid values.');
end
baselineLoad = repmat(baseline24, 2, 1);

requiredFleetColumns = { ...
    'EV_ID', ...
    'ArrivalHour', ...
    'DepartureHour', ...
    'InitialEnergy_kWh', ...
    'TargetEnergy_kWh'};

if ~all(ismember(requiredFleetColumns, ...
        fleet.Properties.VariableNames))
    error('Fleet CSV is missing one or more required columns.');
end

requiredScheduleColumns = { ...
    'Hour','Phase1_kW','Phase2_kW','Phase3_kW'};

if ~all(ismember(requiredScheduleColumns, ...
        uncoordTable.Properties.VariableNames))
    error('Uncoordinated schedule CSV has unexpected columns.');
end

nEV = height(fleet);

if nEV == 0
    error('The fleet CSV contains no EV records.');
end

if height(uncoordTable) ~= nHours
    error('Expected a 48-row uncoordinated schedule.');
end

arrival = round(fleet.ArrivalHour(:));
departure = round(fleet.DepartureHour(:));

requiredEnergy = max( ...
    0, ...
    fleet.TargetEnergy_kWh(:) - fleet.InitialEnergy_kWh(:));

P_uncoord = [ ...
    uncoordTable.Phase1_kW(:), ...
    uncoordTable.Phase2_kW(:), ...
    uncoordTable.Phase3_kW(:)];

hour = (0:nHours-1)';

fprintf('Loaded %d EVs.\n',nEV);
fprintf('Simulation horizon: %d hours.\n',nHours);
fprintf('Total required charging energy: %.4f kWh\n', ...
    sum(requiredEnergy));

%% 3. VALIDATE THE EV CONNECTION WINDOWS

if any(~isfinite(arrival)) || any(~isfinite(departure))
    error('Arrival/departure data contain invalid values.');
end

if any(arrival < 0) || any(departure > nHours) || ...
        any(departure <= arrival)
    error('One or more EV connection windows are invalid.');
end

if any(~isfinite(requiredEnergy)) || any(requiredEnergy < 0)
    error('EV energy requirements contain invalid values.');
end

% Number of hourly charging slots needed per EV.
% The last slot may use less than the full charger rating.
chargeSlots = ceil(requiredEnergy/chargerKW - 1e-10);

% Latest feasible charging start hour.
% DepartureHour is exclusive: an EV departing at hour 32
% can charge in slots up to hour 31.
earliestStart = arrival;
latestStart = departure - chargeSlots;

% An EV needing zero energy does not need a charging session.
zeroEnergy = requiredEnergy < 1e-8;
chargeSlots(zeroEnergy) = 0;
earliestStart(zeroEnergy) = arrival(zeroEnergy);
latestStart(zeroEnergy) = departure(zeroEnergy)-1;

bad = latestStart < earliestStart & ~zeroEnergy;

if any(bad)
    badIDs = fleet.EV_ID(bad);
    error(['Some EVs cannot receive their required energy within ' ...
        'their connection windows. EV IDs: %s'], ...
        mat2str(badIDs(:)'));
end

%% 4. ASSIGN EV PHASES

% Preserve the same round-robin phase assignment used by the
% original fleet-generation code: 25 EVs per phase for 75 EVs.
phase = mod((1:nEV)'-1,nPhases)+1;

phaseCounts = accumarray(phase,1,[nPhases,1]);

fprintf('\nEVs assigned to each phase:\n');
for p = 1:nPhases
    fprintf('Phase %d: %d EVs\n',p,phaseCounts(p));
end

%% 5. CREATE A FEASIBLE INITIAL CHARGING SCHEDULE

% Starting every EV at arrival gives a valid starting chromosome
% whenever the feasibility checks above pass.
xInitial = earliestStart;

% The GA uses integer start-hour variables.
intcon = 1:nEV;
lowerBound = earliestStart;
upperBound = latestStart;

%% 6. DEFINE THE FITNESS FUNCTION

% The fitness function reconstructs individual EV charging sessions,
% adds the aggregate EV demand to the approximate feeder baseline,
% and minimizes the squared deviation from average total demand.
%
% The objective is a simplified approximation. The GA does not call
% OpenDSS during each fitness evaluation.

fitness = @(x) vehicle_schedule_fitness( ...
    x,nEV,nHours,nPhases,phase, ...
    requiredEnergy,arrival,departure, ...
    chargerKW,baselineLoad);

%% 7. CHECK FOR THE GA FUNCTION

if exist('ga','file') ~= 2
    error(['MATLAB function ga was not found. ' ...
        'Check that Global Optimization Toolbox is installed.']);
end

%% 8. SET GA OPTIONS

populationSize = 80;
maxGenerations = 100;

% Generate an initial population with feasible start hours.
% Every candidate stays within each EV's individual start-hour bounds.
initialPopulation = zeros(populationSize,nEV);

initialPopulation(1,:) = xInitial(:)';

for r = 2:populationSize
    for i = 1:nEV
        if lowerBound(i) == upperBound(i)
            initialPopulation(r,i) = lowerBound(i);
        else
            initialPopulation(r,i) = randi( ...
                [lowerBound(i),upperBound(i)]);
        end
    end
end

options = optimoptions('ga', ...
    'Display','iter', ...
    'PopulationSize',populationSize, ...
    'MaxGenerations',maxGenerations, ...
    'FunctionTolerance',1e-6, ...
    'InitialPopulationMatrix',initialPopulation, ...
    'UseVectorized',false);

%% 9. RUN THE GENETIC ALGORITHM

fprintf('\nStarting vehicle-constrained GA...\n');

[xBest,fBest,exitflag,output] = ga( ...
    fitness, ...
    nEV, ...
    [],[],[],[], ...
    lowerBound,upperBound, ...
    [], ...
    intcon, ...
    options);

%% 10. VALIDATE THE GA OUTPUT

if isempty(xBest)
    error('GA returned an empty solution.');
end

if numel(xBest) ~= nEV
    error('GA returned %d variables; expected %d.', ...
        numel(xBest),nEV);
end

if any(~isfinite(xBest))
    error('GA returned invalid decision variables.');
end

% Start hours must be integers and within each EV's valid window.
xBest = round(xBest(:));

if any(xBest < lowerBound) || any(xBest > upperBound)
    error('GA solution violates individual charging-window bounds.');
end

fprintf('\nGA optimization finished.\n');
fprintf('Exit flag: %d\n',exitflag);
fprintf('Best objective value: %.8f\n',fBest);

%% 11. RECONSTRUCT THE OPTIMIZED SCHEDULE

[P_ga,energyDelivered,unmetEnergy] = ...
    build_vehicle_schedule( ...
    xBest,nEV,nHours,nPhases,phase, ...
    requiredEnergy,arrival,departure,chargerKW);

if any(unmetEnergy > 1e-6)
    error('The optimized schedule has unmet EV energy.');
end

%% 12. CHECK ENERGY REQUIREMENTS

fprintf('\nINDIVIDUAL ENERGY VALIDATION\n');
fprintf('----------------------------\n');

fprintf('Required energy: %.6f kWh\n',sum(requiredEnergy));
fprintf('GA scheduled energy: %.6f kWh\n',sum(energyDelivered));
fprintf('Unmet energy: %.8f kWh\n',sum(unmetEnergy));

if abs(sum(requiredEnergy)-sum(energyDelivered)) > 1e-5
    error('Total charging energy does not match required energy.');
end

%% 13. CALCULATE LOAD PROFILES

uncoordTotal = sum(P_uncoord,2);
gaTotal = sum(P_ga,2);

loadUncoord = baselineLoad + uncoordTotal;
loadGA = baselineLoad + gaTotal;

peakUncoord = max(loadUncoord);
peakGA = max(loadGA);

rangeUncoord = max(loadUncoord)-min(loadUncoord);
rangeGA = max(loadGA)-min(loadGA);

if peakUncoord > 0
    peakReductionPercent = ...
        100*(peakUncoord-peakGA)/peakUncoord;
else
    peakReductionPercent = NaN;
end

fprintf('\nLOAD PROFILE COMPARISON\n');
fprintf('-----------------------\n');
fprintf('Uncoordinated peak: %.4f kW\n',peakUncoord);
fprintf('GA estimated peak: %.4f kW\n',peakGA);
fprintf('Uncoordinated load range: %.4f kW\n',rangeUncoord);
fprintf('GA estimated load range: %.4f kW\n',rangeGA);
fprintf('Estimated peak reduction: %.4f percent\n', ...
    peakReductionPercent);

%% 14. SAVE COORDINATED PHASE SCHEDULE

coordinatedTable = table( ...
    hour, ...
    P_ga(:,1), ...
    P_ga(:,2), ...
    P_ga(:,3), ...
    'VariableNames', ...
    {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'});

writetable(coordinatedTable, ...
    fullfile(resultsDir,'coordinated_ev_schedule_GA.csv'));

%% 15. SAVE INDIVIDUAL EV CHARGING START TIMES

vehicleResults = table( ...
    fleet.EV_ID(:), ...
    arrival, ...
    departure, ...
    phase, ...
    requiredEnergy, ...
    xBest, ...
    energyDelivered, ...
    unmetEnergy, ...
    'VariableNames', ...
    {'EV_ID','ArrivalHour','DepartureHour','Phase', ...
     'RequiredEnergy_kWh','GAStartHour', ...
     'EnergyDelivered_kWh','UnmetEnergy_kWh'});

writetable(vehicleResults, ...
    fullfile(resultsDir,'GA_vehicle_schedule_validation.csv'));

%% 16. SAVE COMPARISON SUMMARY

summaryTable = table( ...
    peakUncoord, ...
    peakGA, ...
    rangeUncoord, ...
    rangeGA, ...
    peakReductionPercent, ...
    fBest, ...
    exitflag, ...
    sum(requiredEnergy), ...
    sum(energyDelivered), ...
    sum(unmetEnergy), ...
    'VariableNames', ...
    {'PeakUncoordinated_kW', ...
     'PeakGA_Estimated_kW', ...
     'RangeUncoordinated_kW', ...
     'RangeGA_Estimated_kW', ...
     'PeakReductionPercent', ...
     'Fitness', ...
     'ExitFlag', ...
     'RequiredEnergy_kWh', ...
     'DeliveredEnergy_kWh', ...
     'UnmetEnergy_kWh'});

writetable(summaryTable, ...
    fullfile(resultsDir,'GA_optimization_summary.csv'));

%% 17. PLOT EV CHARGING COMPARISON

figure('Name','EV Charging Schedule Comparison');

plot(hour,uncoordTotal,'o-','LineWidth',1.3);
hold on;
plot(hour,gaTotal,'s-','LineWidth',1.3);

xlabel('Hour index');
ylabel('Aggregate EV charging power (kW)');
title('Uncoordinated vs Vehicle-Constrained GA Charging');

legend('Uncoordinated','GA coordinated','Location','best');
grid on;
xlim([0,nHours-1]);

saveas(gcf,fullfile(resultsDir, ...
    'GA_EV_schedule_comparison.png'));

%% 18. PLOT ESTIMATED FEEDER DEMAND

figure('Name','Estimated Feeder Demand Comparison');

plot(hour,loadUncoord,'o-','LineWidth',1.3);
hold on;
plot(hour,loadGA,'s-','LineWidth',1.3);

xlabel('Hour index');
ylabel('Estimated total demand (kW)');
title('Estimated Demand Before and After GA');

legend('Uncoordinated','GA coordinated','Location','best');
grid on;
xlim([0,nHours-1]);

saveas(gcf,fullfile(resultsDir, ...
    'GA_load_comparison.png'));

%% 19. COMPLETION SUMMARY

fprintf('\n============================================\n');
fprintf('VEHICLE-CONSTRAINED GA FINISHED\n');
fprintf('============================================\n');

fprintf('Coordinated schedule:\n%s\n', ...
    fullfile(resultsDir,'coordinated_ev_schedule_GA.csv'));

fprintf('Vehicle validation:\n%s\n', ...
    fullfile(resultsDir,'GA_vehicle_schedule_validation.csv'));

fprintf('Summary:\n%s\n', ...
    fullfile(resultsDir,'GA_optimization_summary.csv'));

fprintf(['\nBaseline demand uses the 24-hour OpenDSS profile repeated ' ...
    'for hours 24-47. This is a two-day repeated-profile assumption.\n']);
fprintf(['The GA objective is still a simplified load-flattening model; ' ...
    'run the coordinated schedule through OpenDSS for electrical validation.\n']);

%% LOCAL FUNCTION 1: BUILD VEHICLE SCHEDULE

function [P,delivered,unmet] = build_vehicle_schedule( ...
    starts,nEV,nHours,nPhases,phase, ...
    requiredEnergy,arrival,departure,chargerKW)

    P = zeros(nHours,nPhases);
    delivered = zeros(nEV,1);
    unmet = zeros(nEV,1);

    for i = 1:nEV

        remaining = requiredEnergy(i);
        startHour = round(starts(i));

        % Zero-energy vehicles need no charging.
        if remaining <= 1e-8
            continue;
        end

        for h = startHour:departure(i)-1

            if h < arrival(i) || h >= nHours
                continue;
            end

            if remaining <= 1e-8
                break;
            end

            % One-hour slot, with a partial final charging slot allowed.
            p = min(chargerKW,remaining);

            P(h+1,phase(i)) = ...
                P(h+1,phase(i)) + p;

            delivered(i) = delivered(i)+p;
            remaining = max(0,remaining-p);

        end

        unmet(i) = remaining;

    end

end

%% LOCAL FUNCTION 2: FITNESS FUNCTION

function score = vehicle_schedule_fitness( ...
    x,nEV,nHours,nPhases,phase, ...
    requiredEnergy,arrival,departure, ...
    chargerKW,baselineLoad)

    [P,~,unmet] = build_vehicle_schedule( ...
        round(x(:)),nEV,nHours,nPhases,phase, ...
        requiredEnergy,arrival,departure,chargerKW);

    totalEVPower = sum(P,2);
    totalLoad = baselineLoad(:) + totalEVPower;

    averageLoad = mean(totalLoad);

    % Primary objective: flatten the 48-hour load profile.
    score = sum((totalLoad-averageLoad).^2);

    % Strong penalty protects against any unmet-energy issue.
    score = score + 1e8*sum(unmet.^2);

end
