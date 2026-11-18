
%% FINAL EV FLEET INTEGRATION PROJECT COMPARISON
% IEEE 13-Bus Feeder
% Uncoordinated EV Charging vs GA-Coordinated EV Charging
%
% Required input files in the result folder:
%   uncoordinated_ev_results_48h.csv
%   coordinated_opendss_results_48h.csv
%
% Generated output files:
%   final_ev_comparison.csv
%   final_ev_metrics.csv
%   final_ev_demand_comparison.png
%   final_ev_voltage_comparison.png
%   final_ev_charging_comparison.png

clear;
clc;
close all;

%% 1. FOLDER SETTINGS

projectDir = 'C:\Users\Lenovo\Desktop\Project';
resultsDir = fullfile(projectDir,'result');

uncoordFile = fullfile(resultsDir, ...
    'uncoordinated_ev_results_48h.csv');

coordFile = fullfile(resultsDir, ...
    'coordinated_opendss_results_48h.csv');

if ~isfile(uncoordFile)
    error('Cannot find file: %s',uncoordFile);
end

if ~isfile(coordFile)
    error('Cannot find file: %s',coordFile);
end

%% 2. READ INPUT DATA

U = readtable(uncoordFile);
C = readtable(coordFile);

requiredU = {'Hour','EV_Demand_kW','Feeder_kW', ...
    'MinVoltage_pu','MaxVoltage_pu'};

requiredC = {'Hour','Total_EV_kW','Feeder_kW', ...
    'MinVoltage_pu','MaxVoltage_pu','Converged'};

if ~all(ismember(requiredU,U.Properties.VariableNames))
    error('Uncoordinated CSV has unexpected column names.');
end

if ~all(ismember(requiredC,C.Properties.VariableNames))
    error('Coordinated CSV has unexpected column names.');
end

if height(U) ~= height(C)
    error('Input files have different numbers of rows.');
end

if any(U.Hour ~= C.Hour)
    error('Hour columns do not match between the two files.');
end

% Sort by hour to ensure correct plotting.
U = sortrows(U,'Hour');
C = sortrows(C,'Hour');

hour = U.Hour(:);

evU = U.EV_Demand_kW(:);
evC = C.Total_EV_kW(:);

feederU = U.Feeder_kW(:);
feederC = C.Feeder_kW(:);

minVU = U.MinVoltage_pu(:);
minVC = C.MinVoltage_pu(:);

maxVU = U.MaxVoltage_pu(:);
maxVC = C.MaxVoltage_pu(:);

nHours = height(U);

fprintf('Input files loaded successfully.\n');
fprintf('Number of hourly records: %d\n',nHours);

%% 3. CALCULATE FEEDER DEMAND METRICS

peakU = max(feederU,[],'omitnan');
peakC = max(feederC,[],'omitnan');

minimumU = min(feederU,[],'omitnan');
minimumC = min(feederC,[],'omitnan');

rangeU = peakU - minimumU;
rangeC = peakC - minimumC;

if peakU ~= 0
    peakReductionPct = 100*(peakU-peakC)/peakU;
else
    peakReductionPct = NaN;
end

if rangeU ~= 0
    rangeReductionPct = 100*(rangeU-rangeC)/rangeU;
else
    rangeReductionPct = NaN;
end

%% 4. CALCULATE EV CHARGING METRICS

peakEVU = max(evU,[],'omitnan');
peakEVC = max(evC,[],'omitnan');

% Assumes each row represents one hour.
% For a 1-hour interval, kW summed across rows gives kWh.
energyU = sum(evU,'omitnan');
energyC = sum(evC,'omitnan');

if peakEVU ~= 0
    evPeakReductionPct = ...
        100*(peakEVU-peakEVC)/peakEVU;
else
    evPeakReductionPct = NaN;
end

%% 5. CALCULATE VOLTAGE METRICS

minimumVoltageU = min(minVU,[],'omitnan');
minimumVoltageC = min(minVC,[],'omitnan');

maximumVoltageU = max(maxVU,[],'omitnan');
maximumVoltageC = max(maxVC,[],'omitnan');

%% 6. CHECK COORDINATED POWER-FLOW CONVERGENCE

if islogical(C.Converged)
    successfulSolves = sum(C.Converged);
else
    successfulSolves = sum(C.Converged == 1);
end

%% 7. CREATE HOURLY COMPARISON TABLE

hourlyComparison = table( ...
    hour, ...
    evU, ...
    evC, ...
    feederU, ...
    feederC, ...
    minVU, ...
    minVC, ...
    maxVU, ...
    maxVC, ...
    'VariableNames',{ ...
    'Hour', ...
    'Uncoordinated_EV_kW', ...
    'GA_EV_kW', ...
    'Uncoordinated_Feeder_kW', ...
    'GA_Feeder_kW', ...
    'Uncoordinated_MinVoltage_pu', ...
    'GA_MinVoltage_pu', ...
    'Uncoordinated_MaxVoltage_pu', ...
    'GA_MaxVoltage_pu'});

hourlyOutput = fullfile(resultsDir, ...
    'final_ev_comparison.csv');

writetable(hourlyComparison,hourlyOutput);

%% 8. CREATE SUMMARY METRICS TABLE

metricName = { ...
    'Maximum feeder demand (kW)'; ...
    'Minimum feeder demand (kW)'; ...
    'Feeder demand range (kW)'; ...
    'Peak EV charging demand (kW)'; ...
    'EV energy over recorded hours (kWh)'; ...
    'Minimum voltage (p.u.)'; ...
    'Maximum voltage (p.u.)'};

uncoordinatedValues = [ ...
    peakU; ...
    minimumU; ...
    rangeU; ...
    peakEVU; ...
    energyU; ...
    minimumVoltageU; ...
    maximumVoltageU];

coordinatedValues = [ ...
    peakC; ...
    minimumC; ...
    rangeC; ...
    peakEVC; ...
    energyC; ...
    minimumVoltageC; ...
    maximumVoltageC];

metricsTable = table( ...
    metricName, ...
    uncoordinatedValues, ...
    coordinatedValues, ...
    'VariableNames',{ ...
    'Metric', ...
    'Uncoordinated', ...
    'GA_Coordinated'});

metricsOutput = fullfile(resultsDir, ...
    'final_ev_metrics.csv');

writetable(metricsTable,metricsOutput);

%% 9. PLOT FEEDER DEMAND COMPARISON

figure('Name','Final Feeder Demand Comparison');

plot(hour,feederU,'o-','LineWidth',1.3);
hold on;
plot(hour,feederC,'s-','LineWidth',1.3);

xlabel('Hour index');
ylabel('Feeder power magnitude (kW)');
title('Uncoordinated vs GA-Coordinated Feeder Demand');

legend('Uncoordinated','GA-coordinated', ...
    'Location','best');

grid on;
xlim([min(hour),max(hour)]);

saveas(gcf,fullfile(resultsDir, ...
    'final_ev_demand_comparison.png'));

%% 10. PLOT VOLTAGE COMPARISON

figure('Name','Final Voltage Comparison');

plot(hour,minVU,'o-','LineWidth',1.2);
hold on;
plot(hour,minVC,'s-','LineWidth',1.2);
plot(hour,maxVU,'o--','LineWidth',1.2);
plot(hour,maxVC,'s--','LineWidth',1.2);

yline(1.0,':','1.0 p.u.');
yline(1.05,'--','1.05 p.u.');

xlabel('Hour index');
ylabel('Voltage (p.u.)');
title('Voltage Extremes: Uncoordinated vs GA');

legend( ...
    'Uncoordinated minimum', ...
    'GA minimum', ...
    'Uncoordinated maximum', ...
    'GA maximum', ...
    '1.0 p.u.', ...
    '1.05 p.u.', ...
    'Location','best');

grid on;
xlim([min(hour),max(hour)]);

saveas(gcf,fullfile(resultsDir, ...
    'final_ev_voltage_comparison.png'));

%% 11. PLOT EV CHARGING DEMAND COMPARISON

figure('Name','Final EV Charging Comparison');

plot(hour,evU,'o-','LineWidth',1.3);
hold on;
plot(hour,evC,'s-','LineWidth',1.3);

xlabel('Hour index');
ylabel('Aggregate EV charging demand (kW)');
title('EV Charging Before and After GA Optimization');

legend('Uncoordinated','GA-coordinated', ...
    'Location','best');

grid on;
xlim([min(hour),max(hour)]);

saveas(gcf,fullfile(resultsDir, ...
    'final_ev_charging_comparison.png'));

%% 12. PRINT FINAL SUMMARY

fprintf('\n============================================\n');
fprintf('FINAL EV FLEET PROJECT COMPARISON\n');
fprintf('============================================\n');

fprintf('\nFEEDER DEMAND\n');
fprintf('Uncoordinated peak: %.3f kW\n',peakU);
fprintf('GA-coordinated peak: %.3f kW\n',peakC);
fprintf('Peak reduction: %.3f %%\n',peakReductionPct);

fprintf('\nLOAD FLATTENING\n');
fprintf('Uncoordinated demand range: %.3f kW\n',rangeU);
fprintf('GA-coordinated demand range: %.3f kW\n',rangeC);
fprintf('Range reduction: %.3f %%\n',rangeReductionPct);

fprintf('\nEV CHARGING\n');
fprintf('Uncoordinated peak EV demand: %.3f kW\n',peakEVU);
fprintf('GA-coordinated peak EV demand: %.3f kW\n',peakEVC);
fprintf('EV peak reduction: %.3f %%\n',evPeakReductionPct);
fprintf('Uncoordinated EV energy: %.3f kWh\n',energyU);
fprintf('GA-coordinated EV energy: %.3f kWh\n',energyC);

fprintf('\nVOLTAGE\n');
fprintf('Uncoordinated minimum: %.5f p.u.\n',minimumVoltageU);
fprintf('GA-coordinated minimum: %.5f p.u.\n',minimumVoltageC);
fprintf('Uncoordinated maximum: %.5f p.u.\n',maximumVoltageU);
fprintf('GA-coordinated maximum: %.5f p.u.\n',maximumVoltageC);

fprintf('\nPOWER-FLOW CONVERGENCE\n');
fprintf('Successful coordinated solves: %d of %d\n', ...
    successfulSolves,nHours);

fprintf('\nFILES SAVED\n');
fprintf('%s\n',hourlyOutput);
fprintf('%s\n',metricsOutput);
fprintf('%s\n',fullfile(resultsDir, ...
    'final_ev_demand_comparison.png'));
fprintf('%s\n',fullfile(resultsDir, ...
    'final_ev_voltage_comparison.png'));
fprintf('%s\n',fullfile(resultsDir, ...
    'final_ev_charging_comparison.png'));

fprintf('\nComparison completed.\n');

fprintf(['Reminder: these are recorded snapshot results. ' ...
    'Do not describe them as a full time-series simulation ' ...
    'unless the feeder load shapes and simulation clock ' ...
    'are advanced at every time step.\n']);
