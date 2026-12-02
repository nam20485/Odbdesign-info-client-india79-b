using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using CommunityToolkit.Mvvm.Input;
using OdbDesignInfoClient.Core.Services.Interfaces;

namespace OdbDesignInfoClient.Core.ViewModels;

/// <summary>
/// ViewModel for the Drill Tools tab.
/// </summary>
public partial class DrillToolsTabViewModel : ViewModelBase
{
    private readonly IDesignService _designService;

    [ObservableProperty]
    private ObservableCollection<DrillToolRowViewModel> _drillTools = [];

    [ObservableProperty]
    private DrillToolRowViewModel? _selectedTool;

    [ObservableProperty]
    private bool _isLoading;

    [ObservableProperty]
    private int _totalTools;

    private string? _currentDesignId;
    private string? _currentStepName;
    private string? _loadedDesignId;
    private string? _loadedStepName;

    /// <summary>
    /// Initializes a new instance of DrillToolsTabViewModel.
    /// </summary>
    public DrillToolsTabViewModel(IDesignService designService)
    {
        _designService = designService;
    }

    /// <summary>
    /// Loads drill tools for the specified design and step.
    /// Loads once per design/step; repeat activations reuse the in-memory data
    /// unless <paramref name="forceReload"/> is set (Refresh command).
    /// </summary>
    public async Task LoadAsync(string designId, string stepName, CancellationToken cancellationToken = default, bool forceReload = false)
    {
        if (string.IsNullOrEmpty(designId) || string.IsNullOrEmpty(stepName))
            return;

        if (!forceReload && _loadedDesignId == designId && _loadedStepName == stepName)
            return;

        _currentDesignId = designId;
        _currentStepName = stepName;

        IsLoading = true;
        ClearError();
        try
        {
            var drillTools = await _designService.GetDrillToolsAsync(designId, stepName, cancellationToken);
            DrillTools.Clear();

            foreach (var tool in drillTools)
            {
                DrillTools.Add(new DrillToolRowViewModel
                {
                    ToolNumber = tool.ToolNumber,
                    Diameter = tool.Diameter,
                    Shape = tool.Shape,
                    IsPlated = tool.IsPlated,
                    HitCount = tool.HitCount
                });
            }

            TotalTools = DrillTools.Count;
            _loadedDesignId = designId;
            _loadedStepName = stepName;
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (UnauthorizedAccessException)
        {
            SetError("Authentication failed (401). Set ODBDESIGN_REST_USERNAME / ODBDESIGN_REST_PASSWORD and restart.");
        }
        catch (Exception ex)
        {
            SetError($"Failed to load drill tools: {ex.Message}");
        }
        finally
        {
            IsLoading = false;
        }
    }

    /// <summary>
    /// Refreshes the drill tools data.
    /// </summary>
    [RelayCommand]
    public async Task RefreshAsync(CancellationToken cancellationToken = default)
    {
        if (_currentDesignId != null && _currentStepName != null)
        {
            await LoadAsync(_currentDesignId, _currentStepName, cancellationToken, forceReload: true);
        }
    }
}

/// <summary>
/// Row ViewModel for a drill tool.
/// </summary>
public partial class DrillToolRowViewModel : ObservableObject
{
    [ObservableProperty]
    private int _toolNumber;

    [ObservableProperty]
    private double? _diameter;

    [ObservableProperty]
    private string _shape = "Round";

    [ObservableProperty]
    private bool _isPlated;

    [ObservableProperty]
    private int _hitCount;

    [ObservableProperty]
    private bool _isExpanded;

    [ObservableProperty]
    private ObservableCollection<DrillHitRowViewModel> _hits = [];

    /// <summary>
    /// Gets the plating status as a string.
    /// </summary>
    public string PlatingStatus => IsPlated ? "Plated" : "Non-Plated";
}

/// <summary>
/// Row ViewModel for a drill hit location.
/// </summary>
public partial class DrillHitRowViewModel : ObservableObject
{
    [ObservableProperty]
    private double _x;

    [ObservableProperty]
    private double _y;

    [ObservableProperty]
    private string _layer = string.Empty;
}
