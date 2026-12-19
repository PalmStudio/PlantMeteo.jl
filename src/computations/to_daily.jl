"""
    to_daily(weather, args...; radiation_mode=:energy_sum)

Aggregate sub-daily weather to one row per civil day.

Use `to_daily` when the source weather is hourly or sub-hourly and the model expects a standard
daily weather table. The function applies sensible defaults for common variables: it averages
state-like variables, sums precipitation, computes `Tmin` and `Tmax`, and integrates radiation
fluxes over the day.

With `radiation_mode=:both`, `Ri_*_f` holds the duration-weighted mean irradiance
in W m⁻² and `Ri_*_q` holds the integral in MJ m⁻² over the day. Use
`:flux_mean` to keep just the mean. The historical default `:energy_sum`
keeps the integral in `Ri_*_f` for existing daily workflows.

User-supplied transformations can add new daily variables or override those defaults.

# Example

```julia
using PlantMeteo, Dates, Statistics

hourly = Weather([
    Atmosphere(date=DateTime(2025, 7, 1, h), duration=Hour(1), T=18.0 + h, Wind=1.0, Rh=0.60, P=101.3)
    for h in 0:23
])

daily = to_daily(hourly, :T => mean => :Tmean)
```
"""
function to_daily(df, args...; radiation_mode=:energy_sum)
    Tables.istable(df) || throw(ArgumentError("`df` must implement the Tables.jl interface."))
    cols = Tables.columntable(df)

    @assert hasproperty(cols, :date) "The TimeStepTable must have a `date` column."

    # Check that the durations in a day sum up to 24h (86400 seconds):
    check_day_complete(cols)

    def_trans = default_transformation(cols; radiation_mode)
    def_trans_names = new_names(def_trans)
    user_trans_names = new_names(args)

    # remove the default transformations that are overriden by the user:
    deleteat!(
        def_trans,
        findall(x -> x in user_trans_names, def_trans_names)
    )

    years = hasproperty(cols, :year) ? cols.year : Dates.year.(cols.date)
    dayofyear = hasproperty(cols, :dayofyear) ? cols.dayofyear : Dates.dayofyear.(cols.date)
    groups, order = _group_by_day(years, dayofyear)
    transformations = (def_trans..., args...)

    rows = [_daily_row(cols, key, groups[key], transformations) for key in order]

    return TimeStepTable{Atmosphere}(rows, table_metadata(df))
end

function _group_by_day(years, dayofyear)
    groups = Dict{Tuple{Int,Int},Vector{Int}}()
    order = Tuple{Int,Int}[]
    for i in eachindex(years)
        key = (years[i], dayofyear[i])
        if !haskey(groups, key)
            groups[key] = Int[]
            push!(order, key)
        end
        push!(groups[key], i)
    end
    return groups, order
end

function _parse_daily_transformation(t)
    t isa Pair || error("You should apply a transformation to the column to get a daily value.")
    source = t.first

    if t.second isa Pair
        return source, t.second.first, t.second.second
    elseif t.second isa Function
        return source, t.second, Symbol(string(source, "_", t.second))
    elseif t.second isa Symbol
        return source, identity, t.second
    else
        error("The transformation must be a function or a symbol.")
    end
end

function _subset_daily_columns(cols, source, idxs)
    if source isa Symbol
        return (Tables.getcolumn(cols, source)[idxs],)
    end

    (source isa AbstractVector || source isa Tuple) ||
        error("The source columns should be a Symbol or a collection of Symbols.")
    return Tuple(Tables.getcolumn(cols, s)[idxs] for s in source)
end

function _daily_transform_value(cols, idxs, source, fun)
    values = fun(_subset_daily_columns(cols, source, idxs)...)

    if values isa AbstractVector
        length(values) == 1 ||
            error("Daily transformations must return exactly one value per day.")
        return values[1]
    end

    return values
end

function _daily_row(cols, key::Tuple{Int,Int}, idxs, transformations)
    names = Symbol[:year, :dayofyear]
    values = Any[key[1], key[2]]

    for t in transformations
        source, fun, new_name = _parse_daily_transformation(t)
        push!(names, new_name)
        push!(values, _daily_transform_value(cols, idxs, source, fun))
    end

    return NamedTuple{Tuple(names)}(Tuple(values))
end

"""
    new_names(args)

Get the new names of the columns after the transformation provided 
by the user.
"""
function new_names(args)
    new_names = Symbol[]
    for i in args
        if isa(i, Pair)
            if i.second isa Function
                push!(new_names, Symbol(string(i.first, "_", i.second)))
            elseif isa(i.second, Pair)
                push!(new_names, i.second.second)
            elseif isa(i.second, Symbol)
                push!(new_names, i.second)
            else
                error("The transformation must be a function or a symbol.")
            end
        else
            error("You should apply a transformation to the column to get a daily value.")
        end
    end

    return new_names
end

"""
    default_transformation(df; radiation_mode=:energy_sum)

Return the default transformations to apply to the `df` `DataFrame` 
for the `to_daily` function. If the variable is not available, the transformation is not applied.

The default transformations are:

- `:date => (x -> unique(Dates.Date.(x))) => :date`: the date is transformed into a `Date` object
- `:duration => sum => :duration`: the duration is summed
- `:T => minimum => :Tmin`: we use the minimum temperature for Tmin
- `:T => maximum => :Tmax`: and the maximum temperature for Tmax
- `:T => mean => :T`: and the average daily temperature (!= than average of Tmin and Tmax)
- `:Precipitations => sum => :Precipitations`: the precipitations are summed
- `:Rh => mean => :Rh`: the relative humidity is averaged
- `:Wind, :P, :Rh, :Cₐ, :e, :eₛ, :VPD, :ρ, :λ, :γ, :ε, :Δ, :clearness` are 
all averaged
- `[:Ri_SW_f, :duration] => ((x, y) -> sum(x .* Dates.toms.(y)) * 1.0e-9) => :Ri_SW_f`: the irradiance is integrated, so its unit changes from W m⁻² to MJ m⁻² d⁻¹
- All other irradiance variables are also integrated (see the code for details)
"""
function default_transformation(df; radiation_mode=:energy_sum)
    trans = Pair[]

    # The date is only a Date now (and not a DateTime):
    add_transformations!(df, trans, (:date,), (x -> unique(Dates.Date.(x))); error_missing=false)
    add_transformations!(df, trans, (:duration,), sum_duration; error_missing=false)

    # Compute Tmin, Tmax, and cumulate time-steps durations and Precipitations:
    add_transformations!(df, trans, (:T => :Tmin,), minimum; error_missing=false)
    add_transformations!(df, trans, (:T => :Tmax,), maximum; error_missing=false)
    add_transformations!(df, trans, (:T,), Statistics.mean; error_missing=false)
    add_transformations!(df, trans, (:Precipitations,), sum; error_missing=false)

    # Compute the average of the following variables:
    to_average = (
        :Wind, :P, :Rh, :Cₐ, :e, :eₛ, :VPD, :ρ, :λ, :γ, :ε, :Δ, :clearness
    )
    # Note: e.g. Ri_SW_f is the average radiation in W/m²

    add_transformations!(df, trans, to_average, Statistics.mean; error_missing=false)

    radiation_mode in (:energy_sum, :flux_mean, :both) || throw(ArgumentError(
        "Choose radiation_mode=:energy_sum, :flux_mean or :both."
    ))
    for flux in _default_radiation_flux_vars()
        hasproperty(df, flux) || continue
        source = [flux, :duration]
        if radiation_mode != :energy_sum
            push!(trans, source => _daily_mean_flux => flux)
        end
        if radiation_mode != :flux_mean
            quantity = radiation_mode == :both ? Symbol(replace(String(flux), "_f" => "_q")) : flux
            push!(trans, source => _daily_radiation_energy => quantity)
        end
    end

    return trans
end

# Preserve the operation order of the historical daily energy calculation.
_daily_radiation_energy(values, durations) = sum(values .* Dates.toms.(durations)) * 1.0e-9
_daily_mean_flux(values, durations) = MeanWeighted()(values, duration_seconds.(durations))

"""
    sum_duration(x::T) where {T<:AbstractVector{<:Dates.Period}}
    sum_duration(x::T) where {T<:AbstractVector{<:Dates.CompoundPeriod}}

Sum the durations in `x` and return a `Dates.Day` object.
"""
function sum_duration(x::T) where {T<:AbstractVector{<:Dates.Period}}
    return Dates.Day(sum(x))
end

function sum_duration(x::T) where {T<:AbstractVector{<:Dates.CompoundPeriod}}
    return Dates.Day(sum(Dates.periods(sum(x))))
end

"""
    add_transformations!(df, trans, vars, fun; error_missing=false)

Add the `fun` transformations to the `trans` vector for the 
variables `vars` found in the `df` DataFrame.

# Arguments

- `df`: the DataFrame
- `trans`: the vector of transformations (will be modified in-place)
- `vars`: the variables to transform (can be a symbol, a vector of symbols or a pairs :var => :new_var)
- `fun`: the function to apply to the variables
- `error_missing=true`: if `true`, the function returns an error if the variable is not found. If `false`, 
the variable is not added to `trans`.
"""
function add_transformations!(df, trans, vars, fun; error_missing=true)
    for var in vars
        if isa(var, Pair)
            if isa(var.second, Symbol)
                new_var = var.second
            elseif isa(var.second, Pair)
                new_var = var.second.second
            else
                error("The transformation must be a function or a symbol.")
            end
            var = var.first
        else
            new_var = var
        end

        isa(var, Symbol) && (var = [var,])

        add_var = true
        for i in var
            if !hasproperty(df, i)
                if error_missing
                    # If the variable is not in the DataFrame, return an error:
                    error("The variable $i is not in the DataFrame.")
                else
                    # If the variable is not in the DataFrame, we don't add the transformation:
                    add_var = false
                end
            end
        end

        add_var && push!(trans, var => fun => new_var)
    end
end
