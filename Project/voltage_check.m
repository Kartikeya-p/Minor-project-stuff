
%% Diagnose IEEE 13-Bus Voltage Results
clear; clc;

masterFile = ...
    'C:\Users\Lenovo\Desktop\Project\IEEE13Nodeckt.dss';

DSSObj = actxserver('OpenDSSEngine.DSS');

if ~DSSObj.Start(0)
    delete(DSSObj);
    error('OpenDSS failed to start.');
end

cleanupObj = onCleanup(@() delete(DSSObj));

DSSText = DSSObj.Text;
DSSText.Command = ['Compile "' masterFile '"'];

ckt = DSSObj.ActiveCircuit;
DSSText.Command = 'Set Mode=Snapshot';
ckt.Solution.Solve;

if ~ckt.Solution.Converged
    error('Power flow did not converge.');
end

names = string(ckt.AllBusNames(:));

Bus = strings(0,1);
Node = zeros(0,1);
Voltage_V = zeros(0,1);
Base_kV = zeros(0,1);

for k = 1:numel(names)

    ckt.SetActiveBus(char(names(k)));
    b = ckt.ActiveBus;

    nodes = double(b.Nodes(:));
    va = double(b.VMagAngle(:));
    mags = va(1:2:end);

    % OpenDSS Bus.kVBase is normally expressed in kV.
    try
        base = double(b.kVBase);
    catch
        base = NaN;
    end

    n = min(numel(nodes), numel(mags));

    for j = 1:n
        Bus(end+1,1) = names(k);
        Node(end+1,1) = nodes(j);
        Voltage_V(end+1,1) = mags(j);
        Base_kV(end+1,1) = base;
    end
end

T = table(Bus, Node, Voltage_V, Base_kV);

disp(T);

fprintf('\nVoltages below 100 V:\n');
disp(T(T.Voltage_V < 100,:));

fprintf('\nBuses with zero or missing voltage base:\n');
disp(T(isnan(T.Base_kV) | T.Base_kV <= 0,:));

%% Calculate Per-Unit Voltage
% Convert base kV to volts, then divide measured voltage by base voltage.

T.Base_V = T.Base_kV * 1000;
T.Voltage_pu = T.Voltage_V ./ T.Base_V;

fprintf('\nBus-node voltage in per unit:\n');
disp(T(:, {'Bus','Node','Voltage_V','Base_kV','Voltage_pu'}));


%% Calculate per-unit voltage

T.Base_V = T.Base_kV * 1000;
T.Voltage_pu = T.Voltage_V ./ T.Base_V;

disp(T(:, {'Bus','Node','Voltage_V','Base_kV','Voltage_pu'}));

%% Save results

resultsDir = 'C:\Users\Lenovo\Desktop\Project\result';

if ~isfolder(resultsDir)
    mkdir(resultsDir);
end

outputFile = fullfile(resultsDir, 'baseline_bus_node_voltages_pu.csv');

writetable(T, outputFile);

fprintf('Per-unit results saved successfully.\n');

%% Plot per-unit voltage

figure;

plot(1:height(T), T.Voltage_pu, 'o-', 'LineWidth', 1.2);

xlabel('Bus-node index');
ylabel('Voltage (p.u.)');
title('IEEE 13-Bus Base-Case Per-Unit Voltage');

grid on;
yline(1, '--', '1.0 p.u.');
