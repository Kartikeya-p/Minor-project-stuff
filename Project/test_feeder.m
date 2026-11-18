
%% IEEE 13-Bus Feeder: Base-Case Test
clear; clc; close all;

% REPLACE THIS with your actual master-file path.
masterFile = 'C:\Users\Lenovo\Downloads\IEEE13Nodeckt.dss';

% 1. Check that the file exists
if ~isfile(masterFile)
    error('Master file not found. Check masterFile path.');
end

% 2. Start OpenDSS
DSSObj = actxserver('OpenDSSEngine.DSS');
if ~DSSObj.Start(0)
    delete(DSSObj);
    error('OpenDSS engine failed to start.');
end

try
    DSSText = DSSObj.Text;

    % 3. Compile the feeder
    DSSText.Command = ['Compile "' masterFile '"'];

    DSSCircuit = DSSObj.ActiveCircuit;

    if isempty(DSSCircuit.Name)
        error('No active circuit. Check the feeder master file.');
    end

    fprintf('Circuit loaded: %s\n', DSSCircuit.Name);

    % 4. Solve the base-case power flow
    DSSText.Command = 'Set Mode=Snapshot';
    DSSCircuit.Solution.Solve;

    if ~DSSCircuit.Solution.Converged
        error('Power flow did not converge.');
    end

    fprintf('SUCCESS: Base-case power flow converged.\n');

    % 5. Display bus voltages
    busNames = string(DSSCircuit.AllBusNames(:));
    busVoltages = double(DSSCircuit.AllBusVmagPu(:));

    fprintf('Number of buses: %d\n', numel(busNames));

    voltageTable = table(busNames, busVoltages, ...
        'VariableNames', {'Bus','Voltage_pu'});

    disp(voltageTable);

catch ME
    fprintf(2, '\nTEST FAILED:\n%s\n', ME.message);
    rethrow(ME);
end

% 6. Release OpenDSS
delete(DSSObj);
