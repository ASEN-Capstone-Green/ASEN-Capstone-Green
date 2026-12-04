function hp = load_hyperparams(xlsx_path, sheet_name)
% LOAD_HYPERPARAMS  Read label/value pairs from the Data_Hyperparams sheet.
%
%   hp = load_hyperparams("Data_Processing_Budget.xlsx");
%   v  = hp("objwindow_s");          % [nominal, worst case]
%
% Any text cell whose right-hand neighbour is a number is treated as a
% label: hp(label) = [value, value one further right (NaN if none)].
% Labels are matched case-insensitively with extra spaces removed, so rows
% can be moved freely. Labels with a text neighbour (section headers,
% "Value" column titles) are skipped. If a label appears twice with
% numbers, the lower one on the sheet wins.
%
% Reads Excel's cached values: save the workbook in Excel after editing.

    if nargin < 2, sheet_name = "Data_Hyperparams"; end
    C = readcell(xlsx_path, "Sheet", sheet_name);
    hp = containers.Map('KeyType', 'char', 'ValueType', 'any');

    for r = 1:size(C,1)
        for c = 1:size(C,2)-1
            v = C{r,c};
            if ~(ischar(v) || isstring(v)), continue; end
            val = C{r,c+1};
            if ~(isnumeric(val) && isscalar(val)), continue; end
            worst = NaN;
            if c+2 <= size(C,2) && isnumeric(C{r,c+2}) && isscalar(C{r,c+2})
                worst = double(C{r,c+2});
            end
            hp(norm_label(v)) = [double(val), worst];
        end
    end
end

function k = norm_label(s)
    k = char(lower(regexprep(strtrim(string(s)), '\s+', ' ')));
end
